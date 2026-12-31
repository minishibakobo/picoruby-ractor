MRuby::Gem::Specification.new('picoruby-ractor-picobrick') do |spec|
  spec.license = 'MIT'
  spec.author  = 'bash0C7'
  spec.summary = 'picobrick with a Ractor for each connection'

  spec.require_name = 'picobrick-ractor'
  spec.add_dependency 'picoruby-ractor', gemdir: "#{dir}/../picoruby-ractor"
  spec.add_dependency 'picoruby-ractor-socket', gemdir: "#{dir}/../picoruby-ractor-socket"
  spec.add_dependency 'picoruby-picobrick', github: 'minishibakobo/picobrick', checksum_hash: 'e048f5dd9bdf3a4f8c8ebeedeb37f785e8b176f2'
end
