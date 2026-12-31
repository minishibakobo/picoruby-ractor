# PicoRuby on Linux with the Ractor gems and sockets: a VM and a thread for each Ractor.
# How to write the settings of the Ractors in a build config, without environment variables.
#
#   MRUBY_CONFIG=.../build_config/targets/linux.rb rake all
#
# linux_shared.rb is the same but for one line.
def ractor_on_linux(name, **settings)
  MRuby::Build.new(name) do |conf|
    gems = File.expand_path('../../gems', __dir__)
    mruby_gems = "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/mrbgems"

    conf.toolchain :gcc
    conf.cc.defines << 'PICORB_PLATFORM_POSIX' << 'MRB_TICK_UNIT=4' << 'MRB_TIMESLICE_TICK_COUNT=3' << 'MRB_UTF8_STRING'
    conf.cc.defines << 'MRB_INT64' << 'MRB_NO_BOXING'
    conf.picoruby(alloc_estalloc: false)

    %w[mruby-posix minimum core stdlib].each { |box| conf.gembox box }
    %w[mruby-symbol-ext mruby-exit mruby-signal mruby-struct mruby-process mruby-random].each do |gem|
      conf.gem gemdir: "#{mruby_gems}/#{gem}"
    end
    # Sockets, inside Ractors too
    require "#{gems}/picoruby-ractor-socket/build"
    conf.gem core: 'picoruby-socket', &RACTOR_SOCKET
    conf.gem gemdir: "#{gems}/picoruby-ractor-socket"
    conf.gem github: 'minishibakobo/picobrick', checksum_hash: 'e048f5dd9bdf3a4f8c8ebeedeb37f785e8b176f2'
    conf.gem gemdir: "#{gems}/../examples/picobrick-ractor"

    conf.gem(gemdir: "#{gems}/picoruby-ractor") { |g| g.ractor(**settings) }
    %w[sharing active-object pipeline].each { |gem| conf.gem gemdir: "#{gems}/picoruby-ractor-#{gem}" }

    # --- for the examples and the tests ---
    conf.gem github: 'minishibakobo/picoruby-msgpack', checksum_hash: 'c83458264a9d92ca70fd0a51d02e77c1435b874c'
    conf.gem github: 'minishibakobo/picoruby-picotest-parallel', checksum_hash: 'e97d993c6eeddac7a331f94a6a1be81803bca3a1'
    conf.gem core: 'picoruby-picotest'
    conf.gem core: 'picoruby-bin-picoruby'
  end
end

ractor_on_linux('linux', vms: 0) if File.expand_path(MRUBY_CONFIG) == __FILE__
