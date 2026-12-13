// almanac sandbox runtime.
//
// The server starts one of these per sandbox session:
//
//   deno run --no-prompt --no-remote --no-npm --cached-only \
//     --allow-read=<session dir> runtime.ts
//
// so the code it runs has no network, no environment, no subprocesses and
// can read only its own session directory (needed for the dynamic import of
// each run file). Everything it learns about the graph comes over stdio:
//
//   server -> runtime   {"t":"run","id":N,"file":"/abs/run_N.ts"}
//                       {"t":"reply","id":M,"ok":true,"result":...}
//                       {"t":"reply","id":M,"ok":false,"error":"..."}
//   runtime -> server   {"t":"call","id":M,"method":"find","params":{...}}
//                       {"t":"done","id":N,"ok":true,"value":...,"logs":[...]}
//                       {"t":"done","id":N,"ok":false,"error":"...","logs":[...]}
//
// Each run file default-exports `async (kb, session) => ...`; `session` is the
// same object for every run in the session, so variables can be kept on it.

const enc = new TextEncoder();
const dec = new TextDecoder();

// Writes are serialised so concurrent kb calls never interleave lines.
let writing: Promise<void> = Promise.resolve();
function send(msg: unknown): Promise<void> {
  const bytes = enc.encode(JSON.stringify(msg) + "\n");
  writing = writing.then(async () => {
    let off = 0;
    while (off < bytes.length) off += await Deno.stdout.write(bytes.subarray(off));
  });
  return writing;
}

const MAX_LOG_LINES = 200;
let logs: string[] = [];
function fmt(v: unknown): string {
  if (typeof v === "string") return v;
  try {
    return JSON.stringify(v, replacer);
  } catch {
    return String(v);
  }
}
function log(level: string, args: unknown[]) {
  if (logs.length >= MAX_LOG_LINES) {
    if (logs.length === MAX_LOG_LINES) logs.push("... (log truncated)");
    return;
  }
  const line = args.map(fmt).join(" ");
  logs.push(level === "log" ? line : `[${level}] ${line}`);
}
for (const level of ["log", "info", "warn", "error", "debug"] as const) {
  // deno-lint-ignore no-explicit-any
  (console as any)[level] = (...args: unknown[]) => log(level, args);
}

function replacer(_k: string, v: unknown): unknown {
  if (typeof v === "bigint") return v.toString();
  if (v instanceof Map) return Object.fromEntries(v);
  if (v instanceof Set) return [...v];
  if (v === undefined) return null;
  return v;
}

let nextCall = 1;
const pending = new Map<number, { resolve: (v: unknown) => void; reject: (e: Error) => void }>();

function call(method: string, params: unknown = {}): Promise<unknown> {
  const id = nextCall++;
  return new Promise((resolve, reject) => {
    pending.set(id, { resolve, reject });
    send({ t: "call", id, method, params }).catch(reject);
  });
}

const propose = {
  upsertNode: (op: unknown) => call("propose", { op: "upsert_node", ...(op as object) }),
  deleteNode: (id: string) => call("propose", { op: "delete_node", id }),
  relate: (op: unknown) => call("propose", { op: "relate", ...(op as object) }),
  endRelation: (edge_id: string, valid_to?: string) => call("propose", { op: "end_relation", edge_id, valid_to }),
  deleteEdge: (edge_id: string) => call("propose", { op: "delete_edge", edge_id }),
  logEvent: (op: unknown) => call("propose", { op: "log_event", ...(op as object) }),
  deleteEvent: (id: string) => call("propose", { op: "delete_event", id }),
};

const kb = {
  get: (id: string) => call("get", { id }),
  find: (q: unknown) => call("find", q),
  resolve: (name: string, opts: object = {}) => call("resolve", { name, ...opts }),
  neighbors: (id: string, opts: object = {}) => call("neighbors", { id, ...opts }),
  path: (from: string, to: string, opts: object = {}) => call("path", { from, to, ...opts }),
  events: (q: object = {}) => call("events", q),
  search: (text: string, opts: object = {}) => call("search", { text, ...opts }),
  history: (id: string, opts: object = {}) => call("history", { id, ...opts }),
  catalog: () => call("catalog", {}),
  documents: {
    search: (query: string, opts: object = {}) => call("documents.search", { query, ...opts }),
    read: (id: string, opts: object = {}) => call("documents.read", { id, ...opts }),
    stores: () => call("documents.stores", {}),
  },
  preview: () => call("preview", {}),
  changeset: () => call("changeset", {}),
  propose,
};

// Small helpers for the code the librarian writes; declared in kb.d.ts.
const g = globalThis as Record<string, unknown>;
g.today = () => new Date().toISOString().slice(0, 10);
g.addDays = (d: string | Date, n: number) => {
  const t = new Date(typeof d === "string" ? d : d.getTime());
  t.setUTCDate(t.getUTCDate() + n);
  return t.toISOString().slice(0, 10);
};
g.daysBetween = (a: string | Date, b: string | Date) =>
  Math.round((new Date(b).getTime() - new Date(a).getTime()) / 86_400_000);
g.groupBy = <T>(xs: T[], key: string | ((x: T) => unknown)) => {
  const out: Record<string, T[]> = {};
  for (const x of xs) {
    // deno-lint-ignore no-explicit-any
    const k = String(typeof key === "function" ? key(x) : (x as any)?.[key] ?? (x as any)?.props?.[key]);
    (out[k] ??= []).push(x);
  }
  return out;
};
g.sum = <T>(xs: T[], f?: (x: T) => number) => xs.reduce((a, x) => a + (f ? f(x) : Number(x)), 0);
g.sortBy = <T>(xs: T[], f: (x: T) => unknown) =>
  // deno-lint-ignore no-explicit-any
  [...xs].sort((a, b) => ((f(a) as any) < (f(b) as any) ? -1 : (f(a) as any) > (f(b) as any) ? 1 : 0));

const session: Record<string, unknown> = {};
let running = false;

async function run(id: number, file: string) {
  if (running) {
    await send({ t: "done", id, ok: false, error: "another run is in progress", logs: [] });
    return;
  }
  running = true;
  logs = [];
  try {
    const mod = await import("file://" + file);
    const value = await mod.default(kb, session);
    // Round-trip through JSON so unserialisable values fail here, with a
    // clear message, rather than in the server.
    const json = JSON.parse(JSON.stringify(value ?? null, replacer));
    await send({ t: "done", id, ok: true, value: json, logs });
  } catch (e) {
    const err = e instanceof Error ? `${e.name}: ${e.message}${e.stack ? "\n" + e.stack : ""}` : String(e);
    await send({ t: "done", id, ok: false, error: err, logs });
  } finally {
    running = false;
  }
}

function handle(line: string) {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  if (msg.t === "reply") {
    const p = pending.get(msg.id);
    if (!p) return;
    pending.delete(msg.id);
    if (msg.ok) p.resolve(msg.result);
    else p.reject(new Error(msg.error));
  } else if (msg.t === "run") {
    run(msg.id, msg.file);
  }
}

// Line-split stdin by hand: @std/streams would be a remote import.
let buf = "";
for await (const chunk of Deno.stdin.readable) {
  buf += dec.decode(chunk, { stream: true });
  let nl;
  while ((nl = buf.indexOf("\n")) >= 0) {
    const line = buf.slice(0, nl);
    buf = buf.slice(nl + 1);
    handle(line);
  }
}
