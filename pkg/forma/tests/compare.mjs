// 对比测试：同一组用例分别交给本实现和参照引擎，逐字段比较网格检查结果。
// 用法：node compare.mjs <forma-invariants 可执行文件> <cases.json> <参照 forma 仓库目录>
// 整数和布尔值必须相等；浮点数允许 1e-12 的相对误差（三角函数实现不同）。

import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const [toolPath, casesPath, refDir] = process.argv.slice(2);
if (!toolPath || !casesPath || !refDir) {
  console.error("usage: node compare.mjs <forma-invariants> <cases.json> <reference-forma-dir>");
  process.exit(2);
}

const cases = JSON.parse(readFileSync(casesPath, "utf8"));
const run = spawnSync(toolPath, [casesPath], { encoding: "utf8", maxBuffer: 64 << 20 });
if (run.status !== 0) {
  console.error(run.stderr);
  process.exit(1);
}
const ours = new Map(JSON.parse(run.stdout).map((r) => [r.name, r]));

const { loadForma } = await import(pathToFileURL(join(refDir, "lib", "index.mjs")).href);
const engine = await loadForma();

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

function referenceInvariants(c) {
  const session = engine.createSession();
  try {
    session.eval(`part = ${c.call}(${c.args.map(String).join(", ")})`);
    return { ok: session.invariants("part") };
  } catch (e) {
    return { err: String(e.message ?? e) };
  } finally {
    session.free();
  }
}

function compare(ref, got) {
  const diffs = [];
  const note = (f, a, b) => diffs.push(`${f}: ref=${a} ours=${b}`);
  for (const f of [...INT_FIELDS, ...BOOL_FIELDS]) {
    if (ref[f] !== got[f]) note(f, ref[f], got[f]);
  }
  for (const f of FLOAT_FIELDS) {
    if (!floatsMatch(ref[f], got[f])) note(f, ref[f], got[f]);
  }
  for (const f of VEC_FIELDS) {
    for (let i = 0; i < 3; i++) {
      if (!floatsMatch(ref[f][i], got[f][i])) note(`${f}[${i}]`, ref[f][i], got[f][i]);
    }
  }
  const refTags = Object.entries(ref.tags).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  const gotTags = got.tags.map((t) => [t.name, t.count]);
  if (JSON.stringify(refTags) !== JSON.stringify(gotTags)) {
    note("tags", JSON.stringify(refTags), JSON.stringify(gotTags));
  }
  return diffs;
}

let failed = 0;
for (const c of cases) {
  const ref = referenceInvariants(c);
  const got = ours.get(c.name);
  let diffs;
  if (!got) {
    diffs = ["missing from forma-invariants output"];
  } else if (ref.err || got.err) {
    diffs = ref.err && got.err ? [] : [`error mismatch: ref=${ref.err} ours=${got.err}`];
  } else {
    diffs = compare(ref.ok, got.ok);
  }
  const label = ref.err ? "both rejected" : `V=${ref.ok.verts} F=${ref.ok.faces} g=${ref.ok.genus}`;
  console.log(`${diffs.length ? "FAIL" : "ok  "} ${c.name.padEnd(20)} ${label}`);
  for (const d of diffs) console.log(`       ${d}`);
  if (diffs.length) failed++;
}
console.log(`\n${cases.length - failed}/${cases.length} cases match; ` +
  `max float rel diff ${maxRel.toExponential(2)}`);
process.exit(failed ? 1 : 0);
