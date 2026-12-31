// Runs a Ruby program on PicoRuby for WebAssembly with Node:  node wasm.mjs picoruby.js program.rb [args]
// Unlike PicoRuby's own wasm-runner.mjs it gives ARGV, ticks by the clock, does not take a long sleep for the
// end, and tells an exception by its exit status.
import { readFileSync, writeSync } from 'fs';
import { resolve } from 'path';

const [module, program, ...args] = process.argv.slice(2);
let failed = false;
const err = (text) => {
  if (text.startsWith('Exception in task: ')) failed = true;
  writeSync(2, text + '\n');
};
const m = await (await import(resolve(module))).default({ print: (text) => writeSync(1, text + '\n'), printErr: err });
if (m._picorb_init() !== 0) process.exit(70);
globalThis.rubyDone = false;
const quote = (s) => "'" + s.replace(/[\\']/g, '\\$&') + "'";
// all on the first line, so that the numbers of the lines stay
const code = `ARGV = [${args.map(quote).join(', ')}]; at_done = proc { JS.eval("globalThis.rubyDone = true") }; ` +
  readFileSync(program, 'utf8') + '\n;at_done.call\n';
if (m.ccall('picorb_create_task_with_filename', 'number', ['string', 'string'], [code, program]) !== 0) process.exit(71);

let ticked = performance.now();
let longest = 0; // how long the page would have stood still
while (!globalThis.rubyDone && !failed) {
  const t = performance.now();
  const status = m._mrb_run_step_status();
  const now = performance.now();
  longest = Math.max(longest, now - t);
  for (; now - ticked >= 4; ticked += 4) m._mrb_tick_wasm();
  await new Promise((done) => (status === 1 ? setImmediate(done) : setTimeout(done, 1)));
}
if (process.env.WASM_STATS) writeSync(2, `longest_turn_ms ${longest.toFixed(1)}\nmemory_kb ${m.HEAPU8.length / 1024}\n`);
process.exit(failed ? 1 : 0);
