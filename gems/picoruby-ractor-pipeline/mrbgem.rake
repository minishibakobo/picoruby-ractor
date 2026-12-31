MRuby::Gem::Specification.new('picoruby-ractor-pipeline') do |spec|
  spec.license = 'MIT'
  spec.author  = 'Koichi Sasada'
  spec.summary = 'Ractor::Pipeline of ko1/ractor-pipeline, for PicoRuby'

  spec.require_name = 'ractor-pipeline'
  mruby = "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/mrbgems"
  spec.add_dependency 'picoruby-ractor', gemdir: "#{dir}/../picoruby-ractor"
  # Thread, for the feeder that runs beside the terminal operation
  spec.add_dependency 'mruby-task-thread', gemdir: "#{mruby}/mruby-task-thread"
  spec.add_dependency 'mruby-struct', gemdir: "#{mruby}/mruby-struct"
  spec.add_dependency 'mruby-catch', gemdir: "#{mruby}/mruby-catch"
end
