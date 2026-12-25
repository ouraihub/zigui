// Run from zigui: node tests/stateless/upstream/compare.mjs path/to/upstream.trx
// Compare test identities, not source line counts. Only passed, uniquely run cases qualify.
import { readFileSync, readdirSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('.', import.meta.url));
const trx = readFileSync(process.argv[2], 'utf8');
const groups = new Map();
const names = new Set();
for (const [row] of trx.matchAll(/<UnitTestResult\b[^>]*>/g)) {
    const name = row.match(/\btestName="Stateless\.Tests\.([^"]+)"/)?.[1];
    if (!name || !row.includes('outcome="Passed"') || names.has(name))
        throw Error(`Unexpected, duplicate or unsuccessful .NET test: ${name}`);
    names.add(name);
    const key = name.split('(')[0];
    groups.set(key, (groups.get(key) ?? 0) + 1);
}
if (names.size !== 474 || groups.size !== 453) throw Error('Expected full v5.21.0 net8.0 TRX');
const expected = new Set();
for (const [name, count] of groups) {
    if (count === 1) expected.add(name);
    else for (let i = 1; i <= count; i++) expected.add(`${name}#${i}`);
}
const run = spawnSync('zig', ['test', '--dep', 'zigui_stateless',
    '-Mroot=tests/stateless/upstream/root.zig', '-Mzigui_stateless=pkg/stateless/src/root.zig'],
    { encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 });
if (run.error) throw run.error;
if (run.status !== 0) {
    process.stderr.write(run.stderr);
    process.exit(1);
}
const ports = new Map();
for (const match of run.stderr.matchAll(/^\d+\/\d+ .+?\.test\.(.+?)\.\.\.OK\r?$/gm)) {
    const id = match[1];
    if (!expected.delete(id)) throw Error(`Unknown or duplicate Zig test: ${id}`);
    ports.set(id, { kind: 'behavior' });
}
if (expected.size) throw Error(`Not executed successfully: ${[...expected].join(', ')}`);
for (const path of readdirSync(root, { recursive: true }).filter(p => p.endsWith('.zig'))) {
    const lines = readFileSync(join(root, path), 'utf8').split(/\r?\n/);
    for (const [idx, line] of lines.entries()) {
        const id = line.match(/^test "([^"]+)"/)?.[1];
        if (!id) continue;
        const port = ports.get(id);
        if (!port || port.path) throw Error(`Unmatched source declaration: ${id}`);
        port.path = `${path.replaceAll('\\', '/')}:${idx + 1}`;
        const note = lines[idx - 1]?.match(/^\/\/ (DIFF|CLR): (.*)/);
        if (note) Object.assign(port, { kind: note[1], note: note[2] });
    }
}
const counts = { behavior: 0, DIFF: 0, CLR: 0 };
for (const [id, port] of ports) {
    if (!port.path) throw Error(`Missing mapping: ${id}`);
    counts[port.kind]++;
    if (process.argv.includes('--list'))
        console.log([id, port.kind, port.path, port.note ?? ''].join('\t'));
}
console.log(`${groups.size} methods, ${names.size} xUnit rows, ${ports.size} Zig ports`, counts);
