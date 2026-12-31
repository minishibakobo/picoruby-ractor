require_relative '../../upstream/upstream'

MRuby::Gem::Specification.new('picoruby-ractor-active-object') do |spec|
  spec.license = 'MIT'
  spec.author  = 'bash0C7'
  spec.summary = 'Builds Ractor::ActiveObject and Ractor::ActorHash of ko1/ractor-sharing into PicoRuby'

  spec.require_name = 'ractor-active-object'
  spec.rbfiles = Upstream.rbfiles('ractor-sharing', %w[ractor/active_object/future.rb ractor/active_object.rb ractor/actor_hash.rb],
                                  build.gem_clone_dir)

  mruby = "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/mrbgems"
  spec.add_dependency 'picoruby-ractor', gemdir: "#{dir}/../picoruby-ractor"
  spec.add_dependency 'picoruby-regexp'
  # It writes the methods of its proxies with class_eval and a String
  spec.add_dependency 'mruby-eval', gemdir: "#{mruby}/mruby-eval"
  # Mutex, for a Future
  spec.add_dependency 'mruby-task-thread', gemdir: "#{mruby}/mruby-task-thread"
end
