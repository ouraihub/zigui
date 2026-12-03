// 对比测试：基本体不变量与 Forma-Pipe 脚本结果分别和参照引擎逐字段比较。
// 用法：node compare.mjs <invariants-tool> <cases.json> <cases-tool> <script_cases.json> <forma-dir>

import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const [invariantsTool, primitivePath, casesTool, scriptPath, refDir] = process.argv.slice(2);
if (!invariantsTool || !primitivePath || !casesTool || !scriptPath || !refDir) {
  console.error("usage: node compare.mjs <invariants-tool> <cases.json> <cases-tool> <script_cases.json> <forma-dir>");
  process.exit(2);
}

const primitiveCases = JSON.parse(readFileSync(primitivePath, "utf8"));
const scriptCases = JSON.parse(readFileSync(scriptPath, "utf8"));
const engine = await import(pathToFileURL(join(refDir, "lib", "index.mjs")).href).then(({ loadForma }) => loadForma());
let failed = 0;

function runJson(tool, args) {
  const r = spawnSync(tool, args, { encoding: "utf8", maxBuffer: 64 << 20 });
  if (r.status !== 0) {
    console.error(r.stderr);
    process.exit(1);
  }
  return JSON.parse(r.stdout);
}

const primitiveResults = new Map(runJson(invariantsTool, [primitivePath]).map((r) => [r.name, r]));
const INT_FIELDS = ["verts", "edges", "faces", "tris", "euler", "genus", "non_manifold_edges",
  "boundary_edges", "degenerate_faces", "nan_verts", "components"];
const BOOL_FIELDS = ["watertight", "consistent_winding"];
const FLOAT_FIELDS = ["signed_volume", "volume", "surface_area"];
const VEC_FIELDS = ["bbox_min", "bbox_max", "size"];
const REL_TOL = 1e-12;

let maxRel = 0;
function floatsMatch(a, b) {
  const rel = Math.abs(a - b) / Math.max(1, Math.abs(a), Math.abs(b));
  maxRel = Math.max(maxRel, rel);
  return rel <= REL_TOL;
}
function refInvariant(c) {
  const s = engine.createSession();
  try {
    s.eval(`part = ${c.call}(${c.args.map(String).join(", ")})`);
    return { ok: s.invariants("part") };
  } catch (e) {
    return { err: String(e.message ?? e) };
  } finally { s.free(); }
}
function compareInvariant(ref, got) {
  const diffs = [];
  const note = (f, a, b) => diffs.push(`${f}: ref=${a} ours=${b}`);
  for (const f of [...INT_FIELDS, ...BOOL_FIELDS]) if (ref[f] !== got[f]) note(f, ref[f], got[f]);
  for (const f of FLOAT_FIELDS) if (!floatsMatch(ref[f], got[f])) note(f, ref[f], got[f]);
  for (const f of VEC_FIELDS) for (let i = 0; i < 3; i++) {
    if (!floatsMatch(ref[f][i], got[f][i])) note(`${f}[${i}]`, ref[f][i], got[f][i]);
  }
  const a = Object.entries(ref.tags).sort(([x], [y]) => x.localeCompare(y));
  const b = got.tags.map((t) => [t.name, t.count]);
  if (JSON.stringify(a) !== JSON.stringify(b)) note("tags", JSON.stringify(a), JSON.stringify(b));
  return diffs;
}
for (const c of primitiveCases) {
  const ref = refInvariant(c);
  const got = primitiveResults.get(c.name);
  let diffs;
  if (!got) diffs = ["missing from invariants output"];
  else if (ref.err || got.err) diffs = ref.err && got.err ? [] : [`error mismatch: ref=${ref.err} ours=${got.err}`];
  else diffs = compareInvariant(ref.ok, got.ok);
  console.log(`${diffs.length ? "FAIL" : "ok  "} primitive ${c.name}`);
  for (const d of diffs) console.log(`       ${d}`);
  if (diffs.length) failed++;
}

function refScripts(c) {
  const s = engine.createSession();
  const steps = [];
  for (const step of c.steps) {
    try {
      if (step.op === "eval") steps.push({ ok: s.eval(step.code ?? "", { strict: step.strict ?? true }).text });
      else if (step.op === "inspect") steps.push({ ok: s.inspect().text });
      else if (step.op === "tx") steps.push({ ok: s.tx(step.action, step.tag ?? "default") });
      else steps.push({ err: `unknown step '${step.op}'` });
    } catch (e) { steps.push({ err: String(e.message ?? e) }); }
  }
  s.free();
  return { name: c.name, steps };
}
const scriptResults = new Map(runJson(casesTool, ["scripts", scriptPath]).map((r) => [r.name, r]));
for (const c of scriptCases) {
  const ref = refScripts(c);
  const got = scriptResults.get(c.name);
  const diffs = [];
  if (!got) diffs.push("missing from script output");
  else if (got.steps.length !== ref.steps.length) diffs.push(`step count ref=${ref.steps.length} ours=${got.steps.length}`);
  else for (let i = 0; i < ref.steps.length; i++) {
    const a = ref.steps[i]; const b = got.steps[i];
    if (a.ok !== undefined || b.ok !== undefined) {
      if (a.ok !== b.ok) diffs.push(`step ${i}: text differs\nref=${a.ok}\nours=${b.ok}`);
    } else if (a.err !== b.err) diffs.push(`step ${i}: error ref=${a.err} ours=${b.err}`);
  }
  console.log(`${diffs.length ? "FAIL" : "ok  "} script ${c.name}`);
  for (const d of diffs) console.log(`       ${d}`);
  if (diffs.length) failed++;
}
console.log(`\n${primitiveCases.length + scriptCases.length - failed}/${primitiveCases.length + scriptCases.length} cases match; max float rel diff ${maxRel.toExponential(2)}`);
process.exit(failed ? 1 : 0);
