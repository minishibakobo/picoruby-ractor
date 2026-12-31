require_relative '../../upstream/upstream'

MRuby::Gem::Specification.new('picoruby-ractor-pipeline') do |spec|
  spec.license = 'MIT'
  spec.author  = 'bash0C7'
  spec.summary = 'Builds Ractor::Pipeline of ko1/ractor-pipeline into PicoRuby'

  spec.require_name = 'ractor-pipeline'
  spec.rbfiles = Upstream.rbfiles('ractor-pipeline', %w[ractor/pipeline/version.rb ractor/pipeline.rb], build.gem_clone_dir)

  mruby = "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/mrbgems"
  spec.add_dependency 'picoruby-ractor', gemdir: "#{dir}/../picoruby-ractor"
  # Thread, for the feeder that runs beside the terminal operation
  spec.add_dependency 'mruby-task-thread', gemdir: "#{mruby}/mruby-task-thread"
  spec.add_dependency 'mruby-struct', gemdir: "#{mruby}/mruby-struct"
  spec.add_dependency 'mruby-catch', gemdir: "#{mruby}/mruby-catch"
end
