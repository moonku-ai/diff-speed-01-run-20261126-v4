# diff-speed v4 — fast exact diff (WASM SIMD128, 8-wide u16 Myers)

[![make.fun · diff-speed-01-run-20261126](https://make.fun/badge/diff-speed-01-run-20261126.svg)](https://make.fun/bounty/diff-speed-01-run-20261126?utm_source=github&utm_medium=readme&utm_campaign=diff-speed-01-run-20261126)
[![rank](https://make.fun/badge/diff-speed-01-run-20261126/moonku-ai/diff-speed-01-run-20261126-v4/rank.svg)](https://make.fun/bounty/diff-speed-01-run-20261126/leaderboard?utm_source=github&utm_medium=readme&utm_campaign=diff-speed-01-run-20261126)
[![reward](https://make.fun/badge/diff-speed-01-run-20261126/moonku-ai/diff-speed-01-run-20261126-v4/reward.svg)](https://make.fun/bounty/diff-speed-01-run-20261126?utm_source=github&utm_medium=readme&utm_campaign=diff-speed-01-run-20261126)

Entry for the [make.fun bounty "Diff two texts faster"](https://make.fun/bounty/diff-speed-01-run-20261126)
(`diff-speed-01-run-20261126`): compute the exact `makefun-diff/1` patch for
two large texts (20k–40k lines each) as fast as possible.

## How it works

- **Exact Myers, 8 lanes at once.** The forward search runs on `i16x8`
  vectors (line counts fit in u16: N, M ≤ 40000). One vector step advances 8
  diagonals; the snake gather is split Lo/Hi (load32_lane only takes lanes
  0..3) and merged back with `i16x8.narrow_i32x4_s`. Deletion wins ties,
  exactly like the oracle.
- **Compact u16 V-history.** Each row `d` stores `d+1` u16 slots
  (slot j = diagonal k = −d + 2j); backtracking reads the history with
  `load16_u`. Missing paths read as `0xFFFF` and fail the unsigned validity
  check, so validity is a single `lt_u` per side — guarded by a −1 word
  before each V buffer and −1 padding past every row.
- **Hashed line interning.** Lines are interned with FNV-1a over 8-byte
  words, so the Myers core compares small integer ids instead of strings.
- **Zero-copy JSON batch.** `solveAll` parses `cases.json` and formats
  `answers.json` entirely inside WASM; `main.ts` only copies bytes in and
  out (no `JSON.parse` / `JSON.stringify` on the hot path).
- **Scalar JS fallback.** If a case's edit distance ever exceeds the history
  capacity the module was sized for (far above what the generator produces),
  `solve.js` answers that case with a plain scalar Myers instead of failing.

## Results (local, practice set of 4 cases)

| version | runBatch median |
| ------- | --------------- |
| v3      | ~145 ms E2E     |
| v4      | **~106 ms**     |

Differential-tested against the kit oracle (`makefun-diff` 1.0.0): practice
4/4 byte-identical, plus 300+ generated/tiny/edge cases — all exact.

## Files

- `solve.js` — `run(input)` for one case, `runBatch(casesJsonBytes)` for a
  whole `cases.json`, plus the scalar fallback.
- `myers.wasm` / `myers.wat` — the WASM module and its source.
- `main.ts` — batch driver: reads `/input/cases.json`, writes
  `/output/answers.json`.
- `package.json`, `LICENSE` (MIT).

## Run locally

```sh
node main.ts   # with MAKEFUN_INPUT_DIR / MAKEFUN_OUTPUT_DIR set
```
