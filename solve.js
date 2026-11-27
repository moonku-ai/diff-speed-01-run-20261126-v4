// diff-speed v4 — drop-in for makefun-diff 1.0.0.
// Primary path: WASM Myers (SIMD128) in myers.wasm (see myers.wat for the
// source, written from scratch in this session). run(input) answers one case;
// runBatch(casesJsonBytes) answers a whole cases.json in one WASM call
// (zero-copy JSON: no JSON.parse / JSON.stringify on the hot path).
// Fallback: if the WASM traps (only when a case's edit distance D exceeds the
// history capacity the module was sized for — far above anything the case
// generator produces), runJS answers the case with a plain scalar Myers
// written from the same makefun-diff rule, so the entry still answers
// every case exactly instead of failing.

import { readFileSync } from 'node:fs';

const wasmBytes = readFileSync(new URL('./myers.wasm', import.meta.url));
const instance = new WebAssembly.Instance(new WebAssembly.Module(wasmBytes), {});
const mem = instance.exports.memory;
const memU8 = new Uint8Array(mem.buffer);
const enc = new TextEncoder();
const dec = new TextDecoder();

// Memory layout must match myers.wat: input at 0, output at 16M, patch at 96M.
const OUT_PTR = 16777216;
const PATCH_PTR = 100663296;

/** makefun-diff 1.0.0's answer for one case's input, via WASM. */
export function run(input) {
  try {
    const bytes = enc.encode(JSON.stringify({ old: input.old, new: input.new }));
    memU8.set(bytes, 0);
    const len = instance.exports.solveOne(bytes.length);
    return dec.decode(new Uint8Array(mem.buffer, PATCH_PTR, len));
  } catch {
    return runJS(input);
  }
}

/** Answers a whole cases.json (Buffer/Uint8Array) in one WASM call. */
export function runBatch(casesJsonBytes) {
  try {
    memU8.set(casesJsonBytes, 0);
    const len = instance.exports.solveAll(casesJsonBytes.length);
    return new Uint8Array(mem.buffer, OUT_PTR, len);
  } catch {
    const cases = JSON.parse(dec.decode(casesJsonBytes));
    const answers = cases.map((c) => run(c.input));
    return enc.encode(JSON.stringify(answers));
  }
}

// ---------------------------------------------------------------------------
// Scalar fallback: the same rule as makefun-diff 1.0.0, written from its
// header (tokenize; common prefix, then suffix; Myers greedy search keeping
// on each diagonal the path furthest into the old text, deletion on ties,
// never past either end, following every run of equal lines; first path to
// both ends wins; patch with 3 lines of context, hunks merged at <= 6).
// ---------------------------------------------------------------------------

function tokenize(text) {
  const parts = text.split('\n');
  const lines = [];
  const last = parts.length - 1;
  for (let i = 0; i < last; i++) lines.push(parts[i] + '\n');
  if (parts[last] !== '') lines.push(parts[last]);
  return lines;
}

function myersForward(A, B) {
  const N = A.length, M = B.length;
  const rows = [];
  {
    let x = 0, y = 0;
    while (x < N && y < M && A[x] === B[y]) { x++; y++; }
    const row = new Int32Array(1); row[0] = x;
    rows.push(row);
    if (x === N && y === M) return { D: 0, kFinal: 0, rows };
  }
  for (let d = 1; d <= N + M; d++) {
    const prev = rows[d - 1];
    const row = new Int32Array(2 * d + 1);
    row.fill(-1);
    let doneK = null;
    for (let k = -d; k <= d; k += 2) {
      let byDel = -2, xDel = 0;
      const iDel = (k - 1) + (d - 1);
      if (iDel >= 0 && iDel < prev.length) {
        const pv = prev[iDel];
        if (pv >= 0 && pv < N) { byDel = pv; xDel = pv + 1; }
      }
      let byIns = -2, xIns = 0;
      const iIns = (k + 1) + (d - 1);
      if (iIns >= 0 && iIns < prev.length) {
        const pv = prev[iIns];
        const yPrev = pv - (k + 1);
        if (pv >= 0 && yPrev >= 0 && yPrev < M) { byIns = pv - 1; xIns = pv; }
      }
      if (byDel === -2 && byIns === -2) { row[k + d] = -1; continue; }
      let x = byDel >= byIns ? xDel : xIns;
      let y = x - k;
      while (x < N && y < M && A[x] === B[y]) { x++; y++; }
      row[k + d] = x;
      if (x === N && y === M) { doneK = k; break; }
    }
    rows.push(row);
    if (doneK !== null) return { D: d, kFinal: doneK, rows };
  }
  throw new Error('myers: no path');
}

function myersBacktrack(A, B, fwd) {
  const { D, kFinal, rows } = fwd;
  const N = A.length, M = B.length;
  const rev = [];
  let x = N, y = M, k = kFinal;
  for (let d = D; d >= 1; d--) {
    const prev = rows[d - 1];
    let byDel = -2, xDel = 0;
    const iDel = (k - 1) + (d - 1);
    if (iDel >= 0 && iDel < prev.length) {
      const pv = prev[iDel];
      if (pv >= 0 && pv < N) { byDel = pv; xDel = pv + 1; }
    }
    let byIns = -2, xIns = 0;
    const iIns = (k + 1) + (d - 1);
    if (iIns >= 0 && iIns < prev.length) {
      const pv = prev[iIns];
      const yPrev = pv - (k + 1);
      if (pv >= 0 && yPrev >= 0 && yPrev < M) { byIns = pv - 1; xIns = pv; }
    }
    const isDel = byDel >= byIns;
    const x0 = isDel ? xDel : xIns;
    const y0 = x0 - k;
    const snake = x - x0;
    if (snake > 0) rev.push({ kind: '=', count: snake });
    rev.push({ kind: isDel ? '-' : '+', count: 1 });
    if (isDel) { x = x0 - 1; y = y0; k = k - 1; }
    else { x = x0; y = y0 - 1; k = k + 1; }
  }
  if (x > 0) rev.push({ kind: '=', count: x });
  rev.reverse();
  const runs = [];
  for (const r of rev) {
    const last = runs[runs.length - 1];
    if (last && last.kind === r.kind) last.count += r.count;
    else runs.push({ kind: r.kind, count: r.count });
  }
  return runs;
}

const FORMAT = 'makefun-diff/1';
const CONTEXT = 3;

function written(op, line) {
  return line.endsWith('\n') ? `${op}${line}` : `${op}${line}\n%\n`;
}

function runJS(input) {
  const a = tokenize(input.old);
  const b = tokenize(input.new);
  const n = a.length, m = b.length;
  let prefix = 0;
  while (prefix < n && prefix < m && a[prefix] === b[prefix]) prefix++;
  let suffix = 0;
  while (suffix < n - prefix && suffix < m - prefix && a[n - 1 - suffix] === b[m - 1 - suffix]) suffix++;
  const midA = a.slice(prefix, n - suffix);
  const midB = b.slice(prefix, m - suffix);
  const runs = [];
  if (prefix > 0) runs.push({ kind: '=', count: prefix });
  runs.push(...myersBacktrack(midA, midB, myersForward(midA, midB)));
  if (suffix > 0) runs.push({ kind: '=', count: suffix });

  const changes = [];
  let o = 0, p = 0, deleted = 0, inserted = 0;
  for (const r of runs) {
    if (r.kind === '=') { o += r.count; p += r.count; continue; }
    let c = changes.at(-1);
    if (c === undefined || c.o + c.dels !== o || c.p + c.ins !== p) {
      c = { o, p, dels: 0, ins: 0 };
      changes.push(c);
    }
    if (r.kind === '-') { c.dels += r.count; o += r.count; deleted += r.count; }
    else { c.ins += r.count; p += r.count; inserted += r.count; }
  }
  const hunks = [];
  for (const c of changes) {
    const h = hunks.at(-1);
    const prev = h?.at(-1);
    if (prev !== undefined && c.o - (prev.o + prev.dels) <= 2 * CONTEXT) h.push(c);
    else hunks.push([c]);
  }
  const out = [`${FORMAT} old=${n} new=${m} hunks=${hunks.length} deleted=${deleted} inserted=${inserted}\n`];
  for (const h of hunks) {
    const first = h[0];
    const last = h.at(-1);
    const oldStart = Math.max(0, first.o - CONTEXT);
    const newStart = first.p - (first.o - oldStart);
    const after = Math.min(CONTEXT, n - (last.o + last.dels));
    const oldEnd = last.o + last.dels + after;
    const newEnd = last.p + last.ins + after;
    out.push(`@ ${oldStart + 1} ${oldEnd - oldStart} ${newStart + 1} ${newEnd - newStart}\n`);
    let at = oldStart;
    for (const c of h) {
      for (; at < c.o; at++) out.push(written('=', a[at]));
      for (let i = 0; i < c.dels; i++) out.push(written('-', a[c.o + i]));
      for (let i = 0; i < c.ins; i++) out.push(written('+', b[c.p + i]));
      at = c.o + c.dels;
    }
    for (; at < oldEnd; at++) out.push(written('=', a[at]));
  }
  return out.join('');
}
