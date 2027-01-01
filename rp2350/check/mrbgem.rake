MRuby::Gem::Specification.new('picoruby-ractor-check') do |spec|
  spec.license = 'MIT'
  spec.author  = 'bash0C7'
  spec.summary = 'What rp2350/check.rb asks the board'
  spec.require_name = 'ractor-check'
  def spec.ractor_safe? = true
end
