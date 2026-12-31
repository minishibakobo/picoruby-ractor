MRuby::Gem::Specification.new('picoruby-ractor-active-object') do |spec|
  spec.license = 'MIT'
  spec.author  = 'Koichi Sasada'
  spec.summary = 'Ractor::ActiveObject and Ractor::ActorHash of ko1/ractor-sharing, for PicoRuby'

  spec.require_name = 'ractor-active-object'
  mruby = "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/mrbgems"
  spec.add_dependency 'picoruby-ractor', gemdir: "#{dir}/../picoruby-ractor"
  spec.add_dependency 'picoruby-regexp'
  # It writes the methods of its proxies with class_eval and a String
  spec.add_dependency 'mruby-eval', gemdir: "#{mruby}/mruby-eval"
  # Mutex, for a Future
  spec.add_dependency 'mruby-task-thread', gemdir: "#{mruby}/mruby-task-thread"
end
