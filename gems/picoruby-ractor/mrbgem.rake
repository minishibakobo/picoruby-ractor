require_relative 'capabilities/table'
require_relative 'object_types'

MRuby::Gem::Specification.new('picoruby-ractor') do |spec|
  spec.license = 'MIT'
  spec.author  = 'bash0C7'
  spec.summary = 'Ractor for PicoRuby: isolated VMs on threads'

  spec.require_name = 'ractor'

  # The gems a Ractor's VM has, where the build has them: those whose C keeps nothing in static variables.
  # Another gem says so in its mrbgem.rake or its author's build config: `def spec.ractor_safe? = true`.
  # A gem in plain Ruby need not: its classes go over when a block names them.
  safe_gems = %w[
    mruby-array-ext mruby-bigint mruby-catch mruby-class-ext mruby-coerce mruby-compar-ext mruby-complex mruby-data
    mruby-encoding mruby-enum-chain mruby-enum-ext mruby-enum-lazy mruby-enumerator mruby-errno mruby-error mruby-exception-ext
    mruby-exit mruby-fiber mruby-hash-ext mruby-io mruby-kernel-ext mruby-math mruby-metaprog mruby-method
    mruby-numeric-ext mruby-object-ext mruby-pack mruby-proc-ext mruby-process mruby-random mruby-random-urandom
    mruby-range-ext mruby-rational mruby-set mruby-sprintf mruby-strftime mruby-string-ext mruby-struct
    mruby-symbol-ext mruby-toplevel-ext picoruby-base16 picoruby-base64 picoruby-crc picoruby-json picoruby-ractor
    picoruby-random picoruby-time
  ]

  # What the Ractors of this build are, in a build config: conf.gem(...) { |g| g.ractor vms: 4, heap: 192 * 1024 }
  #   vms:    so many VMs in all, each on its thread; the Ractors are tasks of these (src/guest.c). 0: a VM for each
  #           Ractor. :cores: a VM for each core of the machine that it runs on, 7 at most: mruby-task knows 8
  #           (MRB_TASK_MAX_VMS), and one is the main one. Without it, PCs and Linux get :cores, wasm with one thread
  #           and the RP2350 get 1 (the RP2350 can have no other), and other boards and wasm with threads get 0
  #   heap:   a heap of so many bytes for each VM that runs Ractors (src/heap.c).
  #           Needs the VM heap of the boards (alloc_estalloc: true) and GNU ld or lld
  #   share:  how a frozen object goes to another Ractor. :copy, or :frozen (src/region.c), which needs 64 bits and
  #           patches/mruby-shared-contents.patch: without them the build stops and says so
  #   moved:  :checked: what was moved to another Ractor raises wherever a reference to it is left (object_types.rb).
  #           :fast: one that is left in an Array, a Hash, an instance variable or a block may count as an empty object
  #   gems:   the names of more gems that a Ractor's VM has, beside safe_gems
  # What is left out comes from RACTOR_VMS, RACTOR_HEAP_BYTES, RACTOR_SHARE and RACTOR_MOVED in the environment, if they
  # are set.
  def spec.ractor(vms: nil, heap: nil, share: nil, moved: nil, gems: nil)
    @ractor_given = { vms: vms, heap: heap, share: share, moved: moved, gems: gems }.compact
  end

  spec.cc.include_paths << "#{dir}/include"
  raise 'picoruby-ractor runs on the mruby VM: use conf.picoruby' unless build.picoruby?

  machine = "#{MRUBY_ROOT}/mrbgems/picoruby-machine"
  spec.cc.include_paths << "#{machine}/include" << "#{machine}/lib/estalloc"
  spec.cc.include_paths << "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/mrbgems/mruby-task/include"

  if build.posix?
    build.linker.libraries << 'pthread'
    spec.objs << "#{dir}/ports/posix/hal.c".relative_path_from(dir).pathmap("#{build_dir}/%X.o")
  end

  # those of the build that a Ractor's VM has; asked for when all are known
  settings = nil
  vm_gems = lambda do
    names = safe_gems + settings.gems
    build.gems.select do |g|
      g.generate_functions && (names.include?(g.name) || (g.respond_to?(:ractor_safe?) && g.ractor_safe?))
    end
  end

  # ractor_capabilities.json: what the Ractors of this build can do. The lint and test/capabilities.rb read it, and
  # it needs no compiler: rake ractor:capabilities (all the targets of the build config)
  list = "#{build.build_dir}/ractor_capabilities.json"
  sources = [__FILE__, MRUBY_CONFIG, "#{build.build_dir}/mrbgems/active_gems.txt", *Dir["#{dir}/capabilities/*.rb"]]
  task 'ractor:capabilities' => list

  post_user_config do
    settings = RactorCapabilities::Settings.of(build, @ractor_given || {})
    if settings.heap > 0
      cc.defines << "RACTOR_HEAP_BYTES=#{settings.heap}"
      build.linker.flags << '-Wl,--wrap=mrb_basic_alloc_func' # picoruby-bin-picoruby links with these only
    end
    cc.defines << "RACTOR_VMS=#{settings.vms}" if settings.vms > 0
    cc.defines << 'RACTOR_VMS_BY_CORES' if settings.by_cores
    # every C file sees the objects of mruby: the whole build has to know
    build.defines << 'MRB_SHARED_CONTENTS' << 'RACTOR_SHARE=1' if settings.share == :frozen
    RactorObjectTypes.apply(build, settings.types_from_objects?)
    cc.defines << 'RACTOR_TYPES_FROM_OBJECTS' if settings.types_from_objects?

    generated_file list, sources, inputs: [settings.to_h.inspect, settings.gems.inspect] do |f|
      f.puts JSON.pretty_generate(RactorCapabilities.list(build, settings, vm_gems.call.map(&:name)))
    end
  end

  # ractor_vm_gems.c: the table of the gems above that this build has
  gen = "#{build_dir}/gen"
  table = "#{gen}/ractor_vm_gems.c"
  spec.objs << objfile("#{gen}/ractor_vm_gems")
  spec.cc.define_rules(gen, gen)
  file table => [*sources, list] do
    gems = vm_gems.call
    lines = ['#include <mruby.h>', '']
    gems.each { |g| %w[init final].each { |f| lines << "void GENERATED_TMP_mrb_#{g.funcname}_gem_#{f}(mrb_state *);" } }
    lines << '' << 'const struct ractor_vm_gem { void (*init)(mrb_state *); void (*final)(mrb_state *); } ractor_vm_gems[] = {'
    gems.each { |g| lines << "  { GENERATED_TMP_mrb_#{g.funcname}_gem_init, GENERATED_TMP_mrb_#{g.funcname}_gem_final }," }
    lines << '};' << "const int ractor_vm_gems_n = #{gems.size};"
    has_require, has_threads = %w[picoruby-require mruby-task-thread].map { |name| build.gems.any? { |g| g.name == name } }
    lines << '#include <stdbool.h>'
    lines << 'extern const char *prebuilt_gems[]; /* picoruby-require */' if has_require
    lines << "const char **const ractor_prebuilt = #{has_require ? 'prebuilt_gems' : '0'};"
    lines << "const bool ractor_has_threads = #{has_threads};"
    lines << RactorCapabilities.c_tables(JSON.parse(File.read(list), symbolize_names: true))
    mkdir_p gen
    File.write(table, "#{lines.join("\n")}\n")
  end
end
