# PicoRuby on this machine with the Ractor gems.
#
# RACTOR_ALLOC=estalloc     the VM heap of the boards instead of the C library's malloc
# RACTOR_BITS=32            the Integers and the boxing of a board's VM (needs gcc-multilib)
# RACTOR_ERRNO=open         as on a board: the classes of Errno are made when they are asked for, and the module is not frozen
# RACTOR_BOXING=word       a value is one word, as in PicoRuby's own builds for the host and for boards
# RACTOR_VMS=2              the Ractors share so many VMs, as tasks; without it, a VM for each core
# RACTOR_VMS=0              a VM and a thread for each Ractor
# RACTOR_MOVED=fast         what was moved away is not checked for in every place: faster with AOT, see docs/build.md
# RACTOR_WEB=1              sockets inside Ractors, and picobrick with a Ractor for each connection, as in
#                           examples/picobrick-ractor (64 bits only; needs OpenSSL)
# RACTOR_WEB=tasks          the same without the gem of that example: picobrick as it is, to compare
# RACTOR_DEFINES='A=1 B'    more macros
# RACTOR_SANITIZE=thread    or address,undefined
# RACTOR_GC_STRESS=1        a full GC at every allocation; slow, for looking for bugs
MRuby::Build.new(ENV.fetch('RACTOR_TARGET', 'ractor')) do |conf|
  here = File.expand_path('..', __dir__)
  mruby_gems = "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/mrbgems"
  bits32 = ENV['RACTOR_BITS'] == '32'
  estalloc = ENV['RACTOR_ALLOC'] == 'estalloc'

  conf.toolchain :gcc
  conf.cc.defines << 'PICORB_PLATFORM_POSIX' << 'MRB_TICK_UNIT=4' << 'MRB_TIMESLICE_TICK_COUNT=3' << 'MRB_UTF8_STRING'
  if bits32
    conf.cc.defines << 'MRB_INT32' << 'MRB_WORD_BOXING' << 'MRB_32BIT' << '_TIME_BITS=64' << '_FILE_OFFSET_BITS=64'
    [conf.cc, conf.linker].each { |tool| tool.flags << '-m32' }
  else
    conf.cc.defines << 'MRB_INT64' << (ENV['RACTOR_BOXING'] == 'word' ? 'MRB_WORD_BOXING' : 'MRB_NO_BOXING')
  end
  [conf.cc, conf.linker].each { |tool| tool.flags << "-fsanitize=#{ENV['RACTOR_SANITIZE']}" } if ENV['RACTOR_SANITIZE']

  conf.picoruby(alloc_estalloc: estalloc, **(bits32 ? { alloc_align: 4 } : {}))

  if ENV['RACTOR_SANITIZE']
    conf.cc.flags << '-g' << '-O1'
    conf.linker.flags.delete('-s')
  end
  conf.cc.defines << 'MRB_GC_STRESS' if ENV['RACTOR_GC_STRESS']
  conf.cc.defines << 'RACTOR_ERRNO_OPEN' if ENV['RACTOR_ERRNO'] == 'open'
  conf.cc.defines.concat(ENV['RACTOR_DEFINES'].to_s.split)

  %w[mruby-posix minimum core stdlib].each { |name| conf.gembox name }
  # the examples of ractor-sharing use these
  %w[mruby-symbol-ext mruby-exit mruby-signal mruby-struct mruby-process mruby-random].each do |name|
    conf.gem gemdir: "#{mruby_gems}/#{name}"
  end

  # --- the Ractor gems; a program that needs only the first may leave out the others ---
  conf.gem gemdir: "#{here}/gems/picoruby-ractor"
  conf.gem gemdir: "#{here}/gems/picoruby-ractor-sharing"
  conf.gem gemdir: "#{here}/gems/picoruby-ractor-active-object"
  conf.gem gemdir: "#{here}/gems/picoruby-ractor-pipeline"

  if %w[1 tasks].include?(ENV['RACTOR_WEB'])
    require "#{here}/gems/picoruby-ractor-socket/build"
    conf.gem core: 'picoruby-socket', &RACTOR_SOCKET
    conf.gem gemdir: "#{here}/gems/picoruby-ractor-socket"
    # with the picobrick command, which serves a config.ru
    conf.gem github: 'minishibakobo/picobrick', path: 'mrbgems/picobrick-bin', checksum_hash: 'e048f5dd9bdf3a4f8c8ebeedeb37f785e8b176f2'
    conf.gem gemdir: "#{here}/examples/picobrick-ractor" unless ENV['RACTOR_WEB'] == 'tasks'
  end

  # --- for the examples and the tests ---
  conf.gem github: 'minishibakobo/picoruby-msgpack', checksum_hash: 'c83458264a9d92ca70fd0a51d02e77c1435b874c'
  conf.gem github: 'minishibakobo/picoruby-picotest-parallel', checksum_hash: 'e97d993c6eeddac7a331f94a6a1be81803bca3a1'
  conf.gem core: 'picoruby-picotest'
  conf.gem core: 'picoruby-picorubyvm' if estalloc
  conf.gem core: 'picoruby-bin-picoruby'
end
