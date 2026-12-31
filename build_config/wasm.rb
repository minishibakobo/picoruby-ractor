# PicoRuby for WebAssembly with the Ractor gems, to run with Node: the build of PicoRuby's own tests, and these.
#
#   source emsdk/emsdk_env.sh
#   MRUBY_CONFIG=.../build_config/wasm.rb rake
#   node test/wasm.mjs build/picoruby-wasm-test/bin/picoruby.js program.rb
#
# Without more, one thread: the Ractors share a VM (RACTOR_VMS, 1 if not given) that takes turns with the main one.
# RACTOR_WASM_THREADS=16    -pthread, with so many workers ready from the start: a VM and a thread for each Ractor.
#                           A page needs the headers COOP and COEP for it.
# RACTOR_DEFINES='A=1 B'    more macros
#
# The output is always build/picoruby-wasm-test, a name that picoruby-wasm looks for: another setting needs
# another copy of PicoRuby.
threads = ENV['RACTOR_WASM_THREADS'].to_i
# picoruby-wasm links with a command of its own, which takes no flags of a build config
if threads > 0
  ENV['EMCC_CFLAGS'] = "-pthread -sPTHREAD_POOL_SIZE=#{threads} -Wno-pthreads-mem-growth -Wno-unused-command-line-argument"
end

load "#{MRUBY_ROOT}/build_config/picoruby-wasm-test.rb"

conf = MRuby.targets['picoruby-wasm-test']
here = File.expand_path('..', __dir__)
mruby_gems = "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/mrbgems"
# No timer can interrupt Ruby here: a slice ends after so many calls and jumps
conf.cc.defines << 'MRB_USE_REDUCTION'
conf.cc.defines << 'RACTOR_STACK_BYTES=262144' if threads > 0
conf.cc.defines.concat(ENV['RACTOR_DEFINES'].to_s.split)
%w[mruby-symbol-ext mruby-exit mruby-signal mruby-struct mruby-process mruby-random].each do |name|
  conf.gem gemdir: "#{mruby_gems}/#{name}"
end
%w[picoruby-ractor picoruby-ractor-sharing picoruby-ractor-active-object picoruby-ractor-pipeline].each do |name|
  conf.gem gemdir: "#{here}/gems/#{name}"
end
conf.gem github: 'minishibakobo/picoruby-msgpack', checksum_hash: 'c83458264a9d92ca70fd0a51d02e77c1435b874c'
