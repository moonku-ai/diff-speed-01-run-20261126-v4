// diff-speed v4: the harness runs `node /bot/main.ts` (node22). It reads every
// case from /input/cases.json, answers them with solve.js (one WASM batch call
// over the raw bytes), and writes /output/answers.json. Outside a container
// MAKEFUN_INPUT_DIR and MAKEFUN_OUTPUT_DIR stand in for /input and /output.

import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { setFlagsFromString } from 'node:v8';

// V8's incremental marking off, set before solve.js is imported so all of its
// work runs under it (the rules: the house baseline runs with
// --no-incremental-marking, and an entry may tune V8's flags too).
setFlagsFromString('--no-incremental-marking');

/** solve.js, imported by its URL (a .js module carries no types). */
const { runBatch } = (await import(new URL('./solve.js', import.meta.url).href)) as {
  runBatch: (bytes: Uint8Array) => Uint8Array;
};

const INPUT_DIR = process.env.MAKEFUN_INPUT_DIR ?? '/input';
const OUTPUT_DIR = process.env.MAKEFUN_OUTPUT_DIR ?? '/output';

const bytes = readFileSync(join(INPUT_DIR, 'cases.json'));
const answers = runBatch(bytes);
writeFileSync(join(OUTPUT_DIR, 'answers.json'), answers);
