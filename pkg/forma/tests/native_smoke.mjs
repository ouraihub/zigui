import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const binary = resolve(process.argv[2]);
const cwd = mkdtempSync(join(tmpdir(), "forma-"));
const code = 'body = box(1) | smooth() | unwrap(); foot = box(0.4,at=(2,0,0)); temp = box(2); del("temp")';
function run(args, input) {
  const result = spawnSync(binary, args, { cwd, input, encoding: "utf8", timeout: 10000 });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr || result.stdout);
  return result.stdout;
}
function glb(file) {
  const bytes = readFileSync(join(cwd, file));
  assert.equal(bytes.toString("ascii", 0, 4), "glTF");
  return JSON.parse(bytes.toString("utf8", 20, 20 + bytes.readUInt32LE(12)));
}
function call(name, args, id) {
  return { jsonrpc: "2.0", id, method: "tools/call", params: { name, arguments: args } };
}
try {
  run(["eval", "--out", "merged.stl", "-"], code);
  assert.equal(readFileSync(join(cwd, "merged.stl")).readUInt32LE(80), 24);
  run(["eval", "--scene", "--out", "cli.glb", "-"], code);
  const cli = glb("cli.glb");
  assert.deepEqual(cli.nodes.map(node => node.name), ["body", "foot"]);
  assert.ok(cli.meshes.every(mesh => mesh.primitives.every(prim => Number.isInteger(prim.attributes.TEXCOORD_0))));

  const requests = [
    call("eval", { code }, 1),
    call("export", { path: "body.glb", part: "body" }, 2),
    call("export", { path: "body.glb", part: "foot" }, 3),
    call("export", { path: "mcp.glb", scene: true }, 4),
  ];
  const replies = run(["mcp"], requests.map(req => JSON.stringify(req)).join("\n") + "\n")
    .trim().split("\n").map(line => JSON.parse(line).result);
  assert.deepEqual(replies.map(reply => reply.isError), [false, false, true, false]);
  assert.match(replies[1].content[0].text, /V=8 F=6 WT=ok NM=0/);
  assert.match(replies[3].content[0].text, /parts=2/);
  assert.deepEqual(glb("mcp.glb"), cli);
  const single = glb("body.glb");
  const pos = single.meshes[0].primitives[0].attributes.POSITION;
  assert.deepEqual(single.accessors[pos].min, [-0.5, -0.5, -0.5]);
  assert.deepEqual(single.accessors[pos].max, [0.5, 0.5, 0.5]);
} finally {
  rmSync(cwd, { recursive: true, force: true });
}
