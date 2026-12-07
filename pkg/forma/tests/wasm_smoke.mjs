import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { loadForma, FormaSession } from "../tools/forma.mjs";

const [wasmPath] = process.argv.slice(2);
assert.ok(wasmPath, "pass the built forma.wasm path");
const bytes = await readFile(wasmPath);
const module = await WebAssembly.compile(bytes);
assert.deepEqual(WebAssembly.Module.imports(module), []);
const engine = await loadForma(bytes);
assert.match(engine.spec({ gbnf: true }), /root\s+::=/);
assert.equal(engine.spec({ dialect: "compact", gbnf: true }), engine.spec({ gbnf: true }));
assert.match(engine.spec({ dialect: "compact" }), /Forma-DSL/);

const a = engine.createSession();
const b = engine.createSession();
try {
  const obs = a.eval('base = box(2,2,2) | mat("钛",color=(0.4,0.5,0.6))');
  assert.equal(obs.ok, true);
  assert.equal(obs.parts.base.faces, 6);
  assert.equal(obs.parts.base.volume, 8);
  assert.equal(typeof obs.parts.base.tags.top, "number");
  assert.deepEqual(b.inspect().parts, {});
  assert.throws(() => b.invariants(), /NoParts/);
  assert.throws(() => b.eval('external = load("asset.obj")'), /does not supply mesh assets/);

  const overlap = "overlap = box(1) | array(2,step=(0.5,0,0),union=false)";
  assert.throws(() => b.eval(overlap), /overlapping shells/);
  assert.deepEqual(b.inspect().parts, {});
  assert.equal(b.eval(overlap, { strict: false }).ok, false);
  assert.equal(b.invariants("overlap").components, 2);

  const abi = engine.exports;
  const input = abi.forma_alloc(1);
  try {
    new Uint8Array(engine.memory.buffer)[input] = 0xff;
    abi.forma_session_eval(b._id, input, 1, 0, 1);
    assert.throws(() => engine._readResultString(), /InvalidUtf8/);
    abi.forma_session_eval(b._id, input, 2, 0, 1);
    assert.throws(() => engine._readResultString(), /InvalidInputBuffer/);
  } finally {
    abi.forma_dealloc(input, 1);
  }

  a.tx("checkpoint", "起点");
  assert.throws(() => a.eval("temp = box(1); bad = box(-1)"), /box/);
  assert.deepEqual(Object.keys(a.inspect().parts), ["base"]);
  assert.throws(() => a.eval("new temp box 1 1 1\nunknown-command", { dialect: "compact" }), /line 2/);
  assert.deepEqual(Object.keys(a.inspect().parts), ["base"]);
  a.eval("new other box 1 1 1 @ 4 0 0", { dialect: "compact" });
  const queries = a.eval("section(base,0); clearance(base,other)");
  assert.equal(a.invariants().volume, 1);
  assert.equal(a.invariants("other").volume, 1);
  assert.match(queries.text, /loops=1 area=4\.0000/);
  assert.match(queries.text, /CLEAR min_dist=2\.5000/);
  assert.throws(() => a.invariants("absent"), /UnknownPart/);
  a.tx("rollback", "起点");
  assert.deepEqual(Object.keys(a.inspect().parts), ["base"]);
  a.tx("undo");
  assert.deepEqual(Object.keys(a.inspect().parts), ["base", "other"]);
  a.tx("undo");
  a.tx("undo");
  assert.deepEqual(Object.keys(a.inspect().parts), ["base"]);

  const stl = a.exportBytes(".STL");
  assert.equal(new DataView(stl.buffer).getUint32(80, true), 12);
  const glb = a.exportBytes("glb");
  const decode = new TextDecoder();
  assert.equal(decode.decode(glb.subarray(0, 4)), "glTF");
  assert.equal(decode.decode(a.exportBytes("3mf").subarray(0, 2)), "PK");
  assert.match(decode.decode(a.exportBytes("stp")), /^ISO-10303-21;/);
  assert.match(decode.decode(a.exportBytes("obj")), /^# Forma OBJ/);
  assert.match(decode.decode(a.exportBytes("svg")), /<svg /);
  const png = a.exportBytes("png", { size: 128 });
  assert.deepEqual([...png.subarray(0, 8)], [137, 80, 78, 71, 13, 10, 26, 10]);
  assert.equal(new DataView(png.buffer).getUint32(16), 128);
  assert.throws(() => a.exportBytes("png", { size: 127 }), /InvalidSize/);
  assert.equal(decode.decode(glb.subarray(0, 4)), "glTF");
  assert.throws(() => a.exportBytes("no-such-format"), /UnsupportedExtension/);
  assert.equal(a.invariants().verts, 8);

  b.tx("reset");
  b.eval("left = box(1); right = box(1,at=(3,0,0)); temporary = box(2); del(\"temporary\")");
  assert.equal(b.invariants().volume, 2);
  assert.equal(b.invariants("left").volume, 1);
  const assembled = b.exportBytes("stl");
  assert.equal(new DataView(assembled.buffer).getUint32(80, true), 24);

  a.tx("reset");
  assert.deepEqual(a.inspect().parts, {});
  assert.throws(() => a.tx("rollback", "起点"), /unknown checkpoint/);

  const id = b._id;
  b.free();
  const stale = new FormaSession(engine, id);
  assert.throws(() => stale.inspect(), /InvalidSession/);
} finally {
  a.free();
  b.free();
}
