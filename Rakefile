# What there is to run, by what it is for: `rake` alone lists it.
#   quality  does it behave
#   speed    how fast and how light. Nothing else should run meanwhile
#   load     for a long time: does anything stop or grow
# PICORUBY is a checkout of PicoRuby (../picoruby if not given), CRUBY a CRuby 4.1 to compare with (ruby).
PICORUBY = File.expand_path(ENV.fetch('PICORUBY', '../picoruby'), __dir__)
CRUBY = ENV.fetch('CRUBY', 'ruby')
OUT = File.expand_path(ENV.fetch('OUT', 'tmp'), __dir__) # what the measurements write
WASM = "#{PICORUBY}/build/picoruby-wasm-test/bin/picoruby.js"

# Every way of building has a directory of its own in PICORUBY/build, so that only what changed is compiled again
BUILDS = {
  'ractor' => {},
  'own-vm' => { 'RACTOR_VMS' => '0' },
  'one-vm' => { 'RACTOR_VMS' => '1' },
  'fast-moves' => { 'RACTOR_MOVED' => 'fast' },
  'web' => { 'RACTOR_WEB' => '1' },
  'web-tasks' => { 'RACTOR_WEB' => 'tasks' }, # without the gem of examples/picobrick-ractor
  'share' => { 'RACTOR_SHARE' => '1' }, # needs patches/mruby-shared-contents.patch in mruby
  'bits32' => { 'RACTOR_BITS' => '32', 'RACTOR_ALLOC' => 'estalloc', 'RACTOR_VMS' => '1', 'RACTOR_HEAP_BYTES' => '196608' },
  'asan' => { 'RACTOR_VMS' => '2', 'RACTOR_SANITIZE' => 'address,undefined' },
  'tsan' => { 'RACTOR_VMS' => '2', 'RACTOR_WEB' => '1', 'RACTOR_SANITIZE' => 'thread' },
  # without MRB_DEBUG mruby runs the GC where an object is made, but not where memory grows
  'gc-stress' => { 'RACTOR_VMS' => '2', 'RACTOR_GC_STRESS' => '1', 'RACTOR_DEFINES' => 'MRB_DEBUG' }
}.freeze

def build(name)
  env = { 'RACTOR_TARGET' => name, 'MRUBY_CONFIG' => "#{__dir__}/build_config/host.rb", **BUILDS.fetch(name) }
  sh env, 'rake', 'all', chdir: PICORUBY
  "#{PICORUBY}/build/#{name}/bin/picoruby"
end

# The tests of the gems, and moved objects handed to all builtin methods
def tests(name)
  pico = build(name)
  puts "== #{name}"
  sh 'sh', 'test/run.sh', pico
  sh 'ruby', 'test/moved.rb', pico
end

def each_test(name, seconds)
  pico = build(name)
  puts "== #{name}"
  sh 'ruby', 'test/each.rb', '-t', seconds.to_s, pico
end

task(:default) { sh 'rake', '-T', verbose: false }
directory OUT

namespace :wasm do
  task(:build) { sh({ 'MRUBY_CONFIG' => "#{__dir__}/build_config/wasm.rb" }, 'rake', chdir: PICORUBY) }
end

namespace :quality do
  desc 'Builds what changed and runs the tests: the one for every day'
  task(:test) { tests('ractor') }

  desc 'The tests with other settings of the VMs and of moves, with sockets and with 32 bits (needs gcc-multilib)'
  task(:settings) { %w[own-vm one-vm fast-moves web bits32].each { |name| tests(name) } }

  desc 'The tests where Ractors read frozen contents in one place (needs patches/mruby-shared-contents.patch in PICORUBY)'
  task(:share) { tests('share') }

  desc 'The tests on wasm, with Node.js (needs emcc in PATH)'
  task wasm: 'wasm:build' do
    sh 'ruby', 'test/each.rb', 'node', 'test/wasm.mjs', WASM
  end

  desc 'The same programs on CRuby and here: what differs'
  task(:compat) { sh 'ruby', 'compat/compare.rb', 'compat/probes.rb', CRUBY, build('ractor') }

  desc 'The lists of what Ractors can do, and the lint, held against the binaries (needs rubocop)'
  task :lint do
    { 'linux-shared' => 'linux_shared', 'linux' => 'linux' }.each do |name, config|
      sh({ 'MRUBY_CONFIG' => "#{__dir__}/build_config/targets/#{config}.rb" }, 'rake', 'all', chdir: PICORUBY)
      pico = "#{PICORUBY}/build/#{name}/bin/picoruby"
      sh 'ruby', 'test/capabilities.rb', "#{PICORUBY}/build/#{name}/ractor_capabilities.json", pico
      sh 'ruby', 'lint/test/run.rb', "#{name}=#{pico}"
    end
  end

  desc 'The signatures, the comments and their examples, held against the binaries (needs rbs, rdoc and steep)'
  task :types do
    sh 'ruby', 'test/types.rb'
    sh 'ruby', 'test/signatures.rb', build('ractor')
    sh 'ruby', 'test/documents.rb', build('ractor')
  end

  desc 'The tests under AddressSanitizer and UndefinedBehaviorSanitizer, after a change of the C code'
  task(:asan) { ENV['ASAN_OPTIONS'] = 'detect_leaks=0'; each_test('asan', 100) }

  desc 'The tests under ThreadSanitizer'
  task(:tsan) { ENV['TSAN_OPTIONS'] = 'exitcode=0'; each_test('tsan', 100) }

  desc 'The tests with a full GC at every allocation, of objects and of memory (slow)'
  task(:gc_stress) { each_test('gc-stress', 600) }
end

namespace :speed do
  desc 'Time and memory among many Ractors, next to CRuby'
  task(:compare) { sh 'ruby', 'bench/compare.rb', "cruby=#{CRUBY} -W0", "picoruby=#{build('ractor')}" }

  desc 'Programs without Ractors and with them'
  task(:worth) { sh 'ruby', 'bench/worth/run.rb', build('ractor'), '5' }

  desc 'Fiber, Task and Ractor beside each other'
  task which: OUT do
    sh 'sh', 'bench/which_run.sh', "#{OUT}/which", '5', build('ractor'), CRUBY
    sh 'ruby', 'bench/which_table.rb', "#{OUT}/which"
  end

  desc 'What it costs to hand frozen contents over, copied and next to CRuby (RACTOR_SHARE=1 for a build that shares them)'
  task :share do
    sh CRUBY, 'bench/share.rb'
    sh build(ENV['RACTOR_SHARE'] == '1' ? 'share' : 'ractor'), 'bench/share.rb'
  end

  desc 'fib(30) four times on wasm, in turn and by 4 Ractors (needs emcc in PATH)'
  task wasm: 'wasm:build' do
    sh 'node', 'test/wasm.mjs', WASM, 'bench/wasm.rb', 'four', '30'
  end

  desc 'A Web server put together in several ways (needs wrk)'
  task http: OUT do
    rm_f "#{OUT}/http.jsonl"
    sh 'ruby', 'bench/server/http_run.rb', build('web'), "#{OUT}/http.jsonl", '5'
    sh 'ruby', 'bench/server/http_table.rb', "#{OUT}/http.jsonl"
  end

  desc 'picobrick with the gem of examples/picobrick-ractor and without it (needs wrk)'
  task(:picobrick) { sh 'ruby', 'bench/server/picobrick.rb', build('web'), build('web-tasks'), '5' }

  desc 'WebSockets and chat rooms, next to CRuby (needs gcc)'
  task websocket: OUT do
    rm_f "#{OUT}/ws.jsonl"
    sh 'ruby', 'bench/server/ws_run.rb', build('web'), CRUBY, "#{OUT}/ws.jsonl", '5'
    sh 'ruby', 'bench/server/ws_table.rb', "#{OUT}/ws.jsonl"
  end
end

namespace :load do
  desc 'Ractors made and ended without a pause, for SECONDS (1200)'
  task(:ractors) { sh build('ractor'), 'bench/soak.rb', ENV.fetch('SECONDS', '1200') }

  desc 'A Web server without a pause, for SECONDS (540; needs wrk)'
  task(:server) { sh 'ruby', 'bench/server/soak.rb', ENV.fetch('SECONDS', '540'), build('web') }
end
