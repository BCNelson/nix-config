// Split computers' free-text `cpu` into cpu_model, cpu_cores, cpu_threads and cpu_boost_ghz (catalog v2).
// Recognises "Model (N cores / M threads, up to X GHz)"; anything else keeps the whole string as cpu_model.
const computers = await kb.find({ type: "computer", where: { cpu: { exists: true } }, limit: 500 });
for (const c of computers) {
  const text = String(c.props.cpu);
  const m = text.match(/^(.*?)\s*\((\d+)\s*cores?\s*\/\s*(\d+)\s*threads?(?:,\s*up to\s*([\d.]+)\s*GHz)?\)\s*$/i);
  const props: Record<string, unknown> = { cpu: null, cpu_model: m ? m[1] : text };
  if (m) {
    props.cpu_cores = Number(m[2]);
    props.cpu_threads = Number(m[3]);
    if (m[4]) props.cpu_boost_ghz = Number(m[4]);
  }
  await kb.propose.upsertNode({ id: c.id, props });
}
return computers.length;
