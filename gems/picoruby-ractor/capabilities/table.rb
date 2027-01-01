# The settings of a build config (`g.ractor vms: 4`) and the list of what the build can do with them.
require 'json'
require_relative 'behaviours'
require_relative 'scan'

module RactorCapabilities
  # Global variables that each Ractor has of its own; src/code.c gets this list too
  OWN_GLOBALS = %w[$stdin $stdout $stderr $> $DEBUG $VERBOSE $! $@ $~ $_ $/ $& $` $' $+].freeze

  # How a frozen object goes to another Ractor: as a copy, or read by all in one place. The second needs a
  # change to mruby (patches/).
  SHARES = %i[copy frozen].freeze

  # What a reference to an object that was moved away finds, where the reference has the type too (MRB_NO_BOXING)
  MOVES = %i[checked fast].freeze

  # The gems of these names have a feature under another name, or are none
  PREFIX = /\A(?:pico|m)ruby-/

  class Settings
    attr_reader :vms, :heap, :share, :moved, :gems, :threads, :by_cores
    attr_writer :gem_names

    # vms: :cores is kept as the most there can be, and by_cores
    def initialize(vms:, heap:, share:, moved:, boxed:, gems:, threads:, most:)
      @by_cores = vms == :cores
      vms = most if @by_cores
      @most = most
      @boxed = boxed
      @vms, @heap, @share, @moved, @gems, @threads = vms, heap, share, moved, gems, threads
    end

    # given: the keywords of g.ractor; the environment fills in what the build config leaves out
    def self.of(build, given, env = ENV)
      given = { vms: (env['RACTOR_VMS'].to_i if env['RACTOR_VMS'].to_s != ''), heap: env['RACTOR_HEAP_BYTES']&.to_i,
                share: env['RACTOR_SHARE'] == '1' ? :frozen : nil,
                moved: (env['RACTOR_MOVED'].to_sym if env['RACTOR_MOVED'].to_s != '') }.compact.merge(given)
      defines = build.cc.defines.to_a.map(&:to_s)
      wasm = defines.include?('PICORB_PLATFORM_WASM')
      threads = !wasm || [env['EMCC_CFLAGS'], *build.cc.flags].flatten.join(' ').include?('-pthread')
      most = (defines.filter_map { |d| d[/\AMRB_TASK_MAX_VMS=(\d+)/, 1] }.last || 8).to_i - 1
      usual = defines.include?('PICORB_PLATFORM_RP2') ? 1 : threads ? (build.posix? && !wasm ? :cores : 0) : 1
      new(vms: given[:vms] || usual, most: most, heap: given[:heap] || 0, share: given[:share] || :copy,
          moved: given[:moved] || :checked, boxed: defines.any? { |d| d =~ /\AMRB_(WORD|NAN)_BOXING\z/ },
          gems: Array(given[:gems]), threads: threads).tap { |s| s.check(defines) }
    end

    def check(defines)
      bad "vms: #{vms.inspect} is neither :cores nor a number from 0 to #{@most} (mruby-task: MRB_TASK_MAX_VMS, one of them the main VM)" unless
        vms.is_a?(Integer) && vms.between?(0, @most)
      bad 'vms: 0 is a thread for each Ractor, and this build has one thread' if vms == 0 && !threads
      if defines.include?('PICORB_PLATFORM_RP2')
        bad 'vms: has to be 1 on the RP2350, which has one core to spare' if vms != 1
        bad 'heap: is not for the RP2350, which has one VM for all Ractors' if heap != 0
      end
      bad "heap: #{heap.inspect} is not a number of bytes" unless heap.is_a?(Integer) && heap >= 0
      bad 'heap: needs conf.picoruby(alloc_estalloc: true)' if heap > 0 && !defines.include?('PICORB_ALLOC_ESTALLOC')
      bad "share: #{share.inspect} is unknown; there is #{SHARES.map(&:inspect).join(', ')}" unless SHARES.include?(share)
      bad "moved: #{moved.inspect} is unknown; there is #{MOVES.map(&:inspect).join(', ')}" unless MOVES.include?(moved)
      check_frozen(defines) if share == :frozen
    end

    def check_frozen(defines)
      bad 'share: :frozen needs a VM of 64 bits' unless defines.include?('MRB_INT64')
      return if File.read("#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/include/mruby/object.h").include?('MRB_SHARED_CONTENTS')

      bad 'share: :frozen needs patches/mruby-shared-contents.patch in mruby'
    end

    # Whether the build has to be told to ask the object for its type (object_types.rb)
    def types_from_objects? = moved == :checked && !@boxed

    # Whether every reference to a moved object raises
    def moves_checked? = moved == :checked || @boxed

    # Whether the build has the gem
    def gem?(name) = @gem_names.include?(name)

    def to_h = { vms: by_cores ? :cores : vms, heap: heap, share: share, moved: moves_checked? ? :checked : :fast,
                 threads: threads }

    private

    def bad(why) = raise(ArgumentError, "picoruby-ractor: g.ractor #{why}")
  end

  # gems: MRuby::Gem::Specification; safe: the names of those that a Ractor's VM has
  def self.list(build, settings, safe)
    gems = build.gems.map do |g|
      [g.name, c_sources(g, build, settings), g.rbfiles.map(&:to_s), safe.include?(g.name)]
    end
    core = Dir["#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/src/*.c"].sort
    scan = Scan.new(core, gems)
    raises = scan.raises
    settings.gem_names = build.gems.map(&:name)
    behaviours = BEHAVIOURS.to_h { |b| [b.id, b.outcome.call(settings)] }
    {
      schema: 1,
      target: build.name,
      engine: 'mruby',
      settings: settings.to_h,
      features: features(gems, scan, raises, behaviours, settings),
      behaviours: behaviours,
      # what one that waits takes of a PC (64 bits, 100 to 400 of them)
      ractor_kb: settings.vms > 0 ? 3 : 150,
      own_globals: OWN_GLOBALS,
      closed: true, # a constant that is not in the list is not there
      constants: scan.constants,
      raises: raises,
      kernel_raises: scan.kernel
    }
  end

  # What Ractor.supports?(name) answers: a gem's name, for whether a Ractor can use what it brings, and a few more
  def self.features(gems, scan, raises, behaviours, settings)
    list = gems.to_h do |name, c, ruby, safe|
      own = Scan.new([], [[name, c, ruby, safe]]).constants
      # of a gem in plain Ruby some methods may raise: the lint knows which
      [name.sub(PREFIX, '').tr('-', '_'), safe || (c.empty? && (own.empty? || !own.all? { |path| raises.key?(path) }))]
    end
    list['thread'] = behaviours[:thread_inside] == :ok
    list['file'] = scan.constants.include?('File') && (raises.fetch('File', []) & %w[new open read]).empty?
    list['parallel'] = settings.threads
    list['frozen_sharing'] = settings.share != :copy
    list['checked_moves'] = settings.moves_checked?
    list.sort.to_h
  end

  def self.c_sources(gem, build, settings)
    ports = build.effective_ports.map { |p| "#{gem.dir}/ports/#{p}" }.find { |d| File.directory?(d) }
    Dir["#{gem.dir}/src/**/*.c", *("#{ports}/**/*.c" if ports)].reject do |f|
      # src/guest.c gives the VMs that Ractors share a Task of their own
      f.include?('/mrubyc/') || (settings.vms == 0 && f.end_with?('picoruby-ractor/src/guest.c'))
    end.sort
  end

  # The part of the list that the gem itself needs
  def self.c_tables(list)
    yes = list[:features].select { |_, v| v }.keys.map(&:to_s)
    <<~C
      /* what Ractor.supports? says yes to */
      const char *const ractor_features[] = { #{yes.sort.map { |n| "#{n.inspect}, " }.join}0 };
      const int ractor_features_n = #{yes.size};
      /* the global variables that each Ractor has of its own */
      const char *const ractor_own_globals[] = { #{OWN_GLOBALS.map { |n| "#{n.inspect.gsub('\\$', '$')}, " }.join}0 };
    C
  end
end
