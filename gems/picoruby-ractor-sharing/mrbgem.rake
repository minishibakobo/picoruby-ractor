MRuby::Gem::Specification.new('picoruby-ractor-sharing') do |spec|
  spec.license = 'MIT'
  spec.author  = 'bash0C7'
  spec.summary = 'TVar, LockVar, LockHash and KeyLockHash for PicoRuby\'s Ractors'

  spec.require_name = 'ractor-sharing'
  spec.add_dependency 'picoruby-ractor', gemdir: "#{dir}/../picoruby-ractor"

  spec.cc.include_paths << "#{dir}/../picoruby-ractor/include"

  # Its C keeps nothing in static variables but what its locks guard
  def spec.ractor_safe? = true
end
