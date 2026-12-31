require 'digest'

MRuby::Gem::Specification.new('picoruby-picobrick-ractor') do |spec|
  spec.license = 'MIT'
  spec.author  = 'bash0C7'
  spec.summary = 'Opens Picobrick::Server: each connection gets a Ractor instead of a Task'

  spec.require_name = 'picobrick-ractor'

  gems = File.expand_path('../../gems', dir)
  require "#{gems}/picoruby-ractor-socket/build"
  mruby_gems = "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/mrbgems"
  spec.add_dependency 'picoruby-ractor', gemdir: "#{gems}/picoruby-ractor"
  spec.add_dependency 'picoruby-ractor-socket', gemdir: "#{gems}/picoruby-ractor-socket"
  spec.add_dependency 'picoruby-picobrick', github: 'minishibakobo/picobrick', checksum_hash: 'e048f5dd9bdf3a4f8c8ebeedeb37f785e8b176f2'
  # Proc#binding, for the self of an app, and instance_variables
  %w[mruby-binding mruby-proc-binding mruby-metaprog].each { |gem| spec.add_dependency gem, gemdir: "#{mruby_gems}/#{gem}" }

  # What mrblib/picobrick_ractor.rb opens or goes by, as it is in picobrick e048f5d (0.2.0). Another picobrick may do
  # these things in other places, and then connections would get Tasks again, or break: so the build stops.
  opened = {
    'picobrick.rb' => '6f7c5009feca9ef4964cf1e608ad1e04c4bd0b4c07c4ef5a3a3721b147206db1',
    'picobrick_rack_handler.rb' => 'ccc4d0ca00dd9674e4858f805ea73e16b2804d17d8f405c324ef5e22878398c0',
    'picobrick_response.rb' => '9924b53ebe6c0d3885b03f867b4d1525d876da9f418702e5c3c993cd974ee78f',
    'picobrick_server.rb' => '17ccea87145319721873c6d674192beace9b18fe090a6709a7207255a1718b79'
  }
  spec.define_singleton_method(:setup_build) do # called when the build knows all its gems, before it compiles
    super()
    # so that this gem is all that a build config names
    socket = build.gems['picoruby-socket']
    RACTOR_SOCKET.call(socket) unless socket.respond_to?(:ractor_safe?)

    picobrick = build.gems['picoruby-picobrick'].dir
    changed = opened.reject do |file, sha|
      file = "#{picobrick}/mrblib/#{file}"
      File.exist?(file) && Digest::SHA256.file(file).hexdigest == sha
    end
    next if changed.empty?

    raise "picoruby-picobrick-ractor fits picobrick e048f5d, and #{changed.keys.join(', ')} in #{picobrick} is not of that one. " \
          "Name that commit in the build config, or leave this gem out: picobrick then runs with Tasks."
  end
end
