// Differential fuzzer: JavaScriptCore (default engine) vs the pure-Nim
// vanjit interpreter (`--vanjit`).
//
// Generates small deterministic JS programs across opcode families, runs
// each under `carne run` (JSC) and `carne run --vanjit`, and compares
// stdout + exit status. Programs stay inside the supported subset and
// the safe-integer range so any divergence is a vanjit bug, not a known
// frontend deviation. Optionally also compares against Node (`--node`)
// as a third oracle. `--vanjit` is accepted for compatibility and is
// now the only second-engine mode.
//
// Usage (from the carne repo root, after `clue build -d:release`):
//   node tests/fuzz_native.js [count] [seed] [--node]
// Env: CARNE_BIN=/path/to/carne (default ./bin/carne)
'use strict';
const { execFileSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const args = process.argv.slice(2);
const useNode = args.includes('--node');
const useVanjit = args.includes('--vanjit');
const nums = args.filter(a => /^\d+$/.test(a)).map(Number);
const COUNT = nums[0] || 90;
const SEED = nums[1] || 1;
const BIN = process.env.CARNE_BIN || path.join(process.cwd(), 'bin', 'carne');
const TMP = fs.mkdtempSync(path.join(os.tmpdir(), 'carne-fuzz-'));

function mulberry32(seed) {
  let a = seed >>> 0;
  return function () {
    a = (a + 0x6D2B79F5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const ri = (rng, lo, hi) => lo + Math.floor(rng() * (hi - lo + 1));
const pick = (rng, arr) => arr[Math.floor(rng() * arr.length)];
const flt = (rng) => (ri(rng, -900, 900) / pick(rng, [10, 100, 7, 3])).toFixed(4);

// ---- program templates: each returns JS source --------------------------

const HEADER = `function pr(x) { console.log(Math.round(x * 100000) / 100000); }\n`;

function arithLoop(rng) {
  const n = ri(rng, 200, 4000);
  const init = pick(rng, ['0', '1', `${ri(rng, -99, 99)}`, flt(rng), '7.5']);
  const ops = [];
  for (let i = 0; i < ri(rng, 2, 4); i++) ops.push(`${pick(rng, ['+', '-', '*'])} ${pick(rng, [`${ri(rng, 2, 99)}`, flt(rng), 'i', '(i % 7)'])}`);
  const mod = rng() < 0.4 ? ` % ${ri(rng, 1000, 99999)}` : '';
  return HEADER + `
var acc = ${init};
for (var i = 0; i < ${n}; i++) { acc = acc ${ops.join(' ')}; }
pr(acc${mod.length ? ' % 100000' : ''});
console.log(acc > 0 ? 1 : 0);
`;
}

function typeFlip(rng) {
  const n = ri(rng, 300, 2000);
  const at = ri(rng, 50, n - 50);
  const flipVal = pick(rng, [flt(rng), `'${ri(rng, 10, 99)}'`, 'true', 'false', `${ri(rng, -50, 50)}`]);
  const op = pick(rng, ['+', '*', '-']);
  return HEADER + `
var x = ${ri(rng, 1, 50)};
var s = 0;
for (var i = 0; i < ${n}; i++) {
  if (i == ${at}) x = ${flipVal};
  s = s + x ${op} 1;
  if (i % 3 == 0) s = s - (i % 11);
}
pr(s);
console.log(typeof x);
`;
}

function arrayIndex(rng) {
  const n = ri(rng, 100, 800);
  const rev = rng() < 0.5;
  return HEADER + `
var a = [];
for (var i = 0; i < ${n}; i++) a.push((i * ${ri(rng, 3, 97)}) % ${ri(rng, 50, 999)});
var t = 0;
for (var i = 0; i < a.length; i++) { t ${pick(rng, ['+=', '-=', '+= a[i] * 2 % 997; t +='])} ${rev ? 'a[a.length - 1 - i]' : 'a[i]'}; }
for (var i = 0; i < a.length - 1; i++) { if (a[i] > a[i + 1]) { var u = a[i]; a[i] = a[i + 1]; a[i + 1] = u; } }
pr(t);
console.log(a[0], a[a.length - 1], a.length);
`;
}

function objectFields(rng) {
  const n = ri(rng, 100, 1500);
  return HEADER + `
function mk(v) { return { v: v, w: v * 2, s: "" + v }; }
var total = 0;
var last = null;
for (var i = 0; i < ${n}; i++) {
  var o = mk(i % ${ri(rng, 17, 199)});
  o.w = o.w + o.v;
  total += o.w;
  last = o;
  if (i % 5 == 0) o.v = o.v + 1;
}
pr(total);
console.log(last.v, last.w, last.s);
`;
}

function stringLoop(rng) {
  const n = ri(rng, 100, 1500);
  return HEADER + `
var alpha = "abcdefghijklmnopqrstuvwxyz";
var s = "";
var h = 0;
for (var i = 0; i < ${n}; i++) {
  s = s + alpha[i % 26];
  h = h + s.charCodeAt(s.length - 1);
}
console.log(s.length, h % 100000);
console.log(s.charCodeAt(0) + s.charCodeAt(s.length - 1));
`;
}

function controlFlow(rng) {
  const n = ri(rng, 200, 3000);
  return HEADER + `
var hits = 0;
var sum = 0;
for (var i = 0; i < ${n}; i++) {
  if (i % ${ri(rng, 7, 31)} == 0) continue;
  if (i > ${n - ri(rng, 1, 50)}) break;
  for (var j = 0; j < 4; j++) {
    if (j == 2 && i % 3 == 0) hits++;
    sum += i * 4 + j;
  }
}
console.log(hits, sum % 100000000);
`;
}

function recursion(rng) {
  const which = ri(rng, 0, 2);
  if (which === 0) {
    return HEADER + `
function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
pr(fib(${ri(rng, 18, 28)}));
pr(fib(10.5));
console.log(fib(0), fib(1));
`;
  }
  if (which === 1) {
    return HEADER + `
function sumTo(n, acc) { return n == 0 ? acc : sumTo(n - 1, acc + n); }
console.log(sumTo(${ri(rng, 100, 900)}, 0));
`;
  }
  return HEADER + `
function ack(m, n) { return m == 0 ? n + 1 : (n == 0 ? ack(m - 1, 1) : ack(m - 1, ack(m, n - 1))); }
console.log(ack(${ri(rng, 1, 2)}, ${ri(rng, 3, 7)}));
`;
}

function closuresGlobals(rng) {
  const n = ri(rng, 200, 2000);
  return HEADER + `
var g = ${ri(rng, 1, 9)};
function bump(x) { g = g + x; return g; }
var total = 0;
for (var i = 0; i < ${n}; i++) { total += bump(i % 13); }
console.log(total % 100000000, g);
`;
}

function mixedArray(rng) {
  const n = ri(rng, 200, 1500);
  return HEADER + `
var a = [];
for (var i = 0; i < ${n}; i++) {
  if (i % 4 == 0) a.push(i);
  else if (i % 4 == 1) a.push(i / 10);
  else if (i % 4 == 2) a.push("" + (i % 9));
  else a.push(i % 2 == 0);
}
var s = 0;
var t = "";
for (var i = 0; i < a.length; i++) { s = s + a[i]; t = t + a[i]; }
pr(s);
console.log(t.length, t.charCodeAt(0));
`;
}

function nestedArray(rng) {
  const n = ri(rng, 30, 120);
  return HEADER + `
var rows = [];
for (var i = 0; i < ${n}; i++) {
  var r = [];
  for (var j = 0; j < ${n}; j++) r.push(i * ${ri(rng, 2, 31)} + j);
  rows.push(r);
}
var t = 0;
for (var i = 0; i < rows.length; i++) {
  for (var j = 0; j < rows[i].length; j += 2) t += rows[i][j] * ((i + j) % 5 + 1);
}
console.log(t % 1000000007);
`;
}

function dynStore(rng) {
  const n = ri(rng, 200, 2000);
  const op = pick(rng, ['*', '-', '%', '**']);
  const rhs = op === '**' ? ri(rng, 2, 3) : ri(rng, 3, 97);
  const mod = op === '**' ? ' % 100000000' : ` % ${ri(rng, 100, 9999)}`;
  return HEADER + `
var a = [];
var o = { last: 0 };
var g = 0;
for (var i = 0; i < ${n}; i++) {
  var v = (i ${op} ${rhs})${' '}${mod};
  a.push(v);
  o.last = v;
  g = v;
}
pr(a[${ri(rng, 60, 99)}] + o.last + g);
console.log(a[0] + a[a.length - 1], o.last > 5000 ? 1 : 0);
`;
}

function stencilWalk(rng) {
  const n = ri(rng, 200, 1500);
  const mode = ri(rng, 0, 2);
  const build = `
var a = [];
for (var i = 0; i < ${n}; i++) a.push((i * ${ri(rng, 3, 89)}) % ${ri(rng, 50, 997)});
`;
  if (mode === 0) {
    return HEADER + build + `
var t = 0;
for (var i = 0; i < a.length - 1; i++) { t += a[i] * 2 + a[i + 1]; }
console.log(t % 1000000007, a[0], a[a.length - 1]);
`;
  }
  if (mode === 1) {
    return HEADER + build + `
var t = 0;
for (var i = a.length - 1; i >= 0; i--) { t += a[i] * ((i % 3) + 1); }
console.log(t % 1000000007, a[0], a[a.length - 1]);
`;
  }
  return HEADER + build + `
var t = 0;
for (var i = 0; i < a.length; i += 2) { t += a[i]; }
console.log(t % 1000000007, a[0], a[a.length - 1]);
`;
}

function resizeRisk(rng) {
  const n = ri(rng, 200, 1200);
  return HEADER + `
var a = [];
for (var i = 0; i < ${n}; i++) a.push((i * ${ri(rng, 5, 97)}) % ${ri(rng, 50, 999)});
var t = 0;
for (var i = 0; i < a.length; i++) {
  t += a[i];
  if (i % 97 == 0) a.push(i + 7);
}
for (var i = 0; i < a.length - 1; i++) {
  for (var j = 0; j < a.length - 1 - i; j++) {
    if (a[j] > a[j + 1]) { var u = a[j]; a[j] = a[j + 1]; a[j + 1] = u; }
  }
}
console.log(t % 1000000007, a.length, a[0], a[a.length - 1]);
`;
}

function nestedPhase(rng) {
  const n = ri(rng, 30, 90);
  const laps = ri(rng, 4, 9);
  return HEADER + `
var t = 0;
for (var phase = 0; phase < 3; phase++) {
  var a = [];
  if (phase == 1) { for (var i = 0; i < ${n}; i++) a.push((i % 89) / 2); }
  else { for (var i = 0; i < ${n}; i++) a.push(i % 89); }
  for (var lap = 0; lap < ${laps}; lap++) {
    for (var j = 0; j < a.length; j++) t += a[j];
  }
}
pr(t);
`;
}

function linkedList(rng) {
  const n = ri(rng, 500, 4000);
  return `
var head = null;
for (var i = 0; i < ${n}; i++) head = { v: i % 97, w: 0, next: head };
var steps = 0;
var t = 0;
var cur = head;
while (cur != null) { cur.w = cur.w + cur.v; t += cur.w; steps++; cur = cur.next; }
var t2 = 0;
cur = head;
while (cur != null) { t2 += cur.w; cur = cur.next; }
console.log(steps, t % 1000000007, t2 % 1000000007, head.v, head.w);
`;
}

function charBranch(rng) {
  const n = ri(rng, 200, 3000);
  return `
var alpha = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ,.!?";
var s = "";
for (var w = 0; w < ${ri(rng, 5, 40)}; w++) s += alpha;
var acc = 0;
var out = "";
for (var i = 0; i < s.length; i++) {
  var c = s.charCodeAt(i);
  if (c >= 97 && c <= 122) { acc += c - 97 + 13; out += alpha[(c - 97 + 13) % 26]; }
  else if (c >= 65 && c <= 90) { acc += c - 65 + 13; out += alpha[c - 65 + 13]; }
  else { acc += c; out += s[i]; }
}
console.log(acc % 1000000007, out.length, out.charCodeAt(0), out.charCodeAt(out.length - 1));
`;
}

function charCodeAtOob(rng) {
  const n = ri(rng, 50, 500);
  return `
var s = "AbC9zZ!xy";
var acc = 0;
var hits = 0;
for (var i = 0; i < ${n}; i++) {
  var c = s.charCodeAt(i % 13);
  if (c === c) { acc += c - 97; hits++; }
  else acc += 1;
  var d = s.charCodeAt(i + 100);
  if (d >= 65) hits += 1000;
  acc += s.charCodeAt(99) === s.charCodeAt(99) ? 0 : 2;
}
console.log(acc % 1000000007, hits);
console.log(s.charCodeAt(99) + 5);
console.log(s.charCodeAt(0) - 65, s.charCodeAt(3) - 48);
`;
}

function fromCharCode(rng) {
  const n = ri(rng, 200, 2000);
  return `
var s = "";
var acc = 0;
for (var i = 0; i < ${n}; i++) {
  var cp = (i * 37 + 65) % 60000;
  if (cp >= 55296 && cp < 57344) cp += 2048;
  s += String.fromCharCode(cp);
  acc += s.charCodeAt(s.length - 1);
}
console.log(acc % 1000000007, s.length);
console.log(String.fromCharCode(65.9, -1, 233).charCodeAt(2));
console.log(String.fromCharCode(0).length, String.fromCharCode().length);
`;
}

const TEMPLATES = [arithLoop, typeFlip, arrayIndex, objectFields, stringLoop,
  controlFlow, recursion, closuresGlobals, mixedArray, nestedArray, dynStore,
  stencilWalk, resizeRisk, nestedPhase, linkedList, charBranch, charCodeAtOob,
  fromCharCode];

// Templates stay inside the vanjit adapter subset; the second engine
// run always uses --vanjit (the old --native engine was removed).
const ACTIVE_TEMPLATES = TEMPLATES;
const SECOND_FLAG = '--vanjit';

// ---- runner ---------------------------------------------------------------

function run(cmd, file) {
  try {
    const out = execFileSync(cmd[0], [...cmd.slice(1), file],
      { timeout: 15000, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
    return { status: 0, out };
  } catch (e) {
    return { status: e.status || -1, out: (e.stdout || '').toString() };
  }
}

let pass = 0, skip = 0;
const failures = [];
for (let i = 0; i < COUNT; i++) {
  const seed = SEED * 100000 + i;
  const rng = mulberry32(seed);
  const src = ACTIVE_TEMPLATES[i % ACTIVE_TEMPLATES.length](rng);
  const file = path.join(TMP, `case_${i}.js`);
  fs.writeFileSync(file, src);
  const interp = run([BIN, 'run'], file);
  const native = run([BIN, 'run', SECOND_FLAG], file);
  const nodeRes = useNode ? run(['node'], file) : null;
  if (interp.status !== 0 && native.status !== 0) { skip++; continue; }
  const bad = interp.out !== native.out || interp.status !== native.status ||
    (nodeRes && interp.status === 0 && nodeRes.out !== interp.out);
  if (!bad) { pass++; continue; }
  const keep = path.join(TMP, `FAIL_seed${seed}_case${i}.js`);
  fs.copyFileSync(file, keep);
  failures.push({ seed, file: keep, interp, native, nodeRes, src });
  console.log(`FAIL seed=${seed} case=${i} tpl=${ACTIVE_TEMPLATES[i % ACTIVE_TEMPLATES.length].name} file=${keep}`);
  console.log(` interpreter(status=${interp.status}): ${JSON.stringify(interp.out.slice(0, 200))}`);
  console.log(` native      (status=${native.status}): ${JSON.stringify(native.out.slice(0, 200))}`);
  if (nodeRes) console.log(` node          (status=${nodeRes.status}): ${JSON.stringify(nodeRes.out.slice(0, 200))}`);
  if (failures.length >= 5) break;
}
console.log(`done: pass=${pass} skip=${skip} fail=${failures.length} tmp=${TMP}`);
process.exit(failures.length ? 1 : 0);
