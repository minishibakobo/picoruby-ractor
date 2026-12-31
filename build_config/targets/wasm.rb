# The list of what PicoRuby for WebAssembly can do, as a page runs it: one thread for all.
#
#   MRUBY_CONFIG=.../build_config/targets/wasm.rb rake ractor:capabilities
#
# For the list only; no Emscripten is needed. The gems are those of PicoRuby's own tests of wasm.
load "#{MRUBY_ROOT}/build_config/picoruby-wasm-test.rb"

conf = MRuby.targets['picoruby-wasm-test']
gems = File.expand_path('../../gems', __dir__)
mruby_gems = "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/mrbgems"
%w[mruby-symbol-ext mruby-exit mruby-signal mruby-struct mruby-process mruby-random].each do |gem|
  conf.gem gemdir: "#{mruby_gems}/#{gem}"
end
conf.gem(gemdir: "#{gems}/picoruby-ractor") { |g| g.ractor vms: 1 }
%w[sharing active-object pipeline].each { |gem| conf.gem gemdir: "#{gems}/picoruby-ractor-#{gem}" }
conf.gem github: 'minishibakobo/picoruby-msgpack', checksum_hash: 'c83458264a9d92ca70fd0a51d02e77c1435b874c'
