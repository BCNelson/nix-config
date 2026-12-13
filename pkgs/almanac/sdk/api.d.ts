// ---- almanac SDK (static part; the catalog types follow below) ----
//
// Every id is a UUID string. In a proposal, a node created earlier in the same
// changeset can be referenced as "tmp:<label>" (the label you gave it).

export type Id = string;
/** ISO date, YYYY-MM-DD. */
export type DateStr = string;

export interface EdgeView {
  id: Id;
  type: string;
  direction: "out" | "in";
  /** The node at the other end. */
  node: { id: Id; name: string; type: string };
  props: Record<string, unknown>;
  valid_from: DateStr | null;
  valid_to: DateStr | null;
}

export interface EventView {
  id: Id;
  node_id: Id;
  node_name: string;
  kind: string;
  at: string;
  props: Record<string, unknown>;
  note: string;
  refs: { role: string; id: Id; name: string }[];
}

export interface NodeBase {
  id: Id;
  type: string;
  labels: string[];
  name: string;
  aliases: string[];
  created_at: string;
  updated_at: string;
  /** Only filled by kb.get(). */
  edges?: EdgeView[];
  /** Only filled by kb.get(): the most recent events. */
  recent_events?: EventView[];
}

export type Op<V> = V | {
  eq?: V; ne?: V; lt?: V; lte?: V; gt?: V; gte?: V;
  in?: V[];
  /** Case-insensitive substring match (strings). */
  contains?: string;
  exists?: boolean;
};
export type Where<P> = { [K in keyof P]?: Op<NonNullable<P[K]> extends (infer E)[] ? E : NonNullable<P[K]>> };

export interface FindCommon<P> {
  /** Filters on props, ANDed. Lists match when they contain the value. */
  where?: Where<P>;
  /** Case-insensitive substring match on name and aliases. */
  name?: string;
  /** Prop name, or "name" | "created_at" | "updated_at"; prefix "-" for descending. */
  order_by?: string;
  /** Default 100, max 500. */
  limit?: number;
}

export interface SearchHit {
  kind: "node" | "event" | "chunk";
  id: Id;
  node_id: Id;
  node_name: string;
  node_type: string;
  text: string;
  score: number;
}

export interface Candidate {
  id: Id;
  name: string;
  type: string;
  aliases: string[];
  score: number;
  why: string;
}

export interface Graph {
  nodes: { id: Id; name: string; type: string; depth: number }[];
  edges: { id: Id; src: Id; type: string; dst: Id; valid_from: DateStr | null; valid_to: DateStr | null }[];
}

export interface Revision {
  id: number;
  entity_kind: string;
  entity_id: string;
  op: string;
  before: unknown;
  after: unknown;
  actor: string;
  reason: string;
  at: string;
}

export interface UpsertNode {
  /** Existing node to update. Omit to create. */
  id?: Id;
  /** Label for a new node so later proposals can say "tmp:<label>". */
  tmp?: string;
  type?: string;
  name?: string;
  aliases?: string[];
  /**
   * Merged into existing props; a null value removes the prop. Ref fields
   * (see the catalog) take node ids and become edges.
   */
  props?: Record<string, unknown>;
  /** Extra traits beyond the type's. */
  traits?: string[];
  /** When the change happened (YYYY-MM-DD): dates edges of history-keeping ref fields (installed_in, member_of). Without it, a replaced link ends today and a first link has an unknown start. */
  as_of?: DateStr;
}

export interface Relate {
  src: Id;
  type: string;
  dst: Id;
  props?: Record<string, unknown>;
  valid_from?: DateStr;
  valid_to?: DateStr;
}

export interface LogEvent {
  node: Id;
  kind: string;
  /** ISO date or timestamp; defaults to now. */
  at?: string;
  props?: Record<string, unknown>;
  note?: string;
  /** Other nodes involved, by role: { vendor: id, parts: [id, id] }. */
  refs?: Record<string, Id | Id[]>;
}

export interface Preview {
  ok: boolean;
  changes: string[];
  errors: string[];
  warnings: string[];
}

export interface DocumentText {
  name: string;
  status: "ok" | "empty" | "error" | "pending" | null;
  total_chars?: number;
  offset?: number;
  text: string;
  /** More text after this window. */
  more?: boolean;
}

export interface StoreDoc {
  store: string;
  /** The store's id for it (for paperless: the document id). */
  key: string;
  title: string;
  snippet?: string;
  url?: string;
  /** Node id, if already attached in almanac. */
  attached: Id | null;
}

export interface Kb {
  /** A node with its edges and recent events. */
  get(id: Id): Promise<AnyNode>;
  /** Nodes of a type, or with a trait, filtered on props. */
  find<T extends keyof TypeMap>(q: { type: T } & FindCommon<TypeMap[T]["props"]>): Promise<TypeMap[T][]>;
  find<R extends keyof TraitMap>(q: { trait: R } & FindCommon<TraitMap[R]["props"]>): Promise<TraitMap[R][]>;
  find(q: FindCommon<Record<string, unknown>>): Promise<AnyNode[]>;
  /** "the fridge" -> likely nodes, best first. Use before creating a node. */
  resolve(name: string, opts?: { type?: string; trait?: string; limit?: number }): Promise<Candidate[]>;
  /** The graph around a node. depth 1-3. as_of filters edges by validity. */
  neighbors(id: Id, opts?: { edge?: string | string[]; direction?: "out" | "in" | "both"; depth?: number; as_of?: DateStr }): Promise<Graph>;
  /** Shortest path between two nodes, ignoring direction. */
  path(from: Id, to: Id, opts?: { max_depth?: number }): Promise<Graph | null>;
  events(q?: { node?: Id; kind?: string; ref?: Id; since?: string; until?: string; limit?: number }): Promise<EventView[]>;
  /** Hybrid keyword + semantic search over node and event cards. */
  search(text: string, opts?: { mode?: "hybrid" | "keyword" | "semantic"; type?: string; trait?: string; limit?: number }): Promise<SearchHit[]>;
  history(id: Id, opts?: { limit?: number }): Promise<Revision[]>;
  catalog(): Promise<unknown>;
  /** Saved views from the catalog (maintenanceDue, computerSummary, ...). */
  views: Views;
  /** Documents (manuals, contracts, receipts): files in a document store, as `document` nodes linked `about` other nodes. */
  documents: {
    /** attached: hits in attached documents' text (node_id is the document); in_stores: the stores' own search. */
    search(query: string, opts?: { store?: string; limit?: number }): Promise<{ attached: SearchHit[]; in_stores: StoreDoc[] }>;
    /** Read extracted text, `length` characters from `offset` (default 6000). */
    read(id: Id, opts?: { offset?: number; length?: number }): Promise<DocumentText>;
    stores(): Promise<{ name: string; kind: string; caps: Record<string, unknown> }[]>;
  };
  /** Validate the pending changeset without writing anything. */
  preview(): Promise<Preview>;
  /** The pending changeset's operations. */
  changeset(): Promise<unknown[]>;
  /** Queue changes. Nothing is written until the changeset is committed. */
  propose: {
    upsertNode(op: UpsertNode): Promise<{ index: number; ref: string }>;
    deleteNode(id: Id): Promise<{ index: number }>;
    relate(op: Relate): Promise<{ index: number }>;
    endRelation(edge_id: Id, valid_to?: DateStr): Promise<{ index: number }>;
    deleteEdge(edge_id: Id): Promise<{ index: number }>;
    logEvent(op: LogEvent): Promise<{ index: number }>;
    deleteEvent(id: Id): Promise<{ index: number }>;
  };
}

/** Kept across runs in the same session. */
export type Session = Record<string, any>;

declare global {
  function today(): DateStr;
  function addDays(d: DateStr | Date, n: number): DateStr;
  function daysBetween(a: DateStr | Date, b: DateStr | Date): number;
  function groupBy<T>(xs: T[], key: string | ((x: T) => unknown)): Record<string, T[]>;
  function sum<T>(xs: T[], f?: (x: T) => number): number;
  function sortBy<T>(xs: T[], f: (x: T) => unknown): T[];
}
