MRuby::Gem::Specification.new('picoruby-ractor-socket') do |spec|
  spec.license = 'MIT'
  spec.author  = 'bash0C7'
  spec.summary = 'Sockets inside Ractors, and sockets that move from one Ractor to another'

  spec.require_name = 'ractor-socket'
  raise 'picoruby-ractor-socket needs the sockets of a POSIX build with mruby-io' unless build.posix? && build.picoruby?

  spec.add_dependency 'picoruby-ractor', gemdir: "#{dir}/../picoruby-ractor"
  spec.add_dependency 'picoruby-socket'
  spec.cc.include_paths << "#{dir}/../picoruby-ractor/include"
  spec.cc.include_paths << "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/mrbgems/mruby-io/include"
  def spec.ractor_safe? = true
  # its classes go to a Ractor when one needs them: src/ractor_socket.c has the list
  def spec.ractor_carries = %w[picoruby-socket]
end
