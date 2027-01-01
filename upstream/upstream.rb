require 'fileutils'
require 'tmpdir'

# The gems of others that picoruby-ractor-active-object and picoruby-ractor-pipeline build in. They are not in this
# repository: a build gets each with git, at one commit, keeps it beside the other gems that it has downloaded, and
# compiles its files as they are.
module Upstream
  Source = Struct.new(:name, :repository, :commit, :variable) do
    def to_s = "#{name}-#{commit[0, 12]}"
  end

  SOURCES = [
    Source.new('ractor-sharing', 'https://github.com/ko1/ractor-sharing', '801f3f1572a4722fb8f254202caa9dca7fe3ebea', 'RACTOR_SHARING_DIR'),
    Source.new('ractor-pipeline', 'https://github.com/ko1/ractor-pipeline', 'e0dfbdc394ef2bdb8b11afbc6270a346decefa0d', 'RACTOR_PIPELINE_DIR')
  ].to_h { |gem| [gem.name, gem] }.freeze

  # Builds these files of the gem's lib/ into the gem of spec, in this order. Each may ask for the others with
  # require_relative, and they are there already: so the files run with an object of their own for self (upstream.c),
  # which answers that, and not with the main object of the program.
  def self.build(spec, name, files)
    lib = "#{find(SOURCES.fetch(name), spec.build.gem_clone_dir)}/lib"
    missing = files.reject { |file| File.file?("#{lib}/#{file}") }
    raise "picoruby-ractor: no #{missing.join(', ')} in #{lib}" unless missing.empty?

    paths = files.map { |file| "#{lib}/#{file}" }
    # the list of what the build can do reads them too (picoruby-ractor/capabilities)
    spec.define_singleton_method(:ractor_rbfiles) { paths }
    gen = "#{spec.build_dir}/gen"
    code = "#{gen}/upstream_code.c"
    spec.objs << spec.objfile("#{gen}/upstream_code")
    spec.cc.define_rules(gen, gen)
    spec.cc.include_paths << "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/include"
    Rake::FileTask.define_task code => [spec.build.mrbcfile, __FILE__, "#{__dir__}/upstream.c", *paths] do
      FileUtils.mkdir_p gen
      File.open(code, 'w') do |f|
        spec.mrbc.run f, paths, "upstream_code_#{spec.funcname}", cdump: false
        f.puts "#define UPSTREAM_CODE upstream_code_#{spec.funcname}", "#define UPSTREAM_INIT mrb_#{spec.funcname}_gem_init", "#define UPSTREAM_FINAL mrb_#{spec.funcname}_gem_final"
        f.puts File.read("#{__dir__}/upstream.c")
      end
    end
  end

  # The directory that the variable names, or that of the download
  def self.find(gem, directory)
    given = ENV[gem.variable].to_s
    return File.expand_path(given) unless given.empty?

    kept = "#{directory}/#{gem}"
    download(gem, kept) unless File.directory?(kept)
    kept
  end

  # It gets its name when it is complete, so what an interrupted build leaves is not taken for it
  def self.download(gem, kept)
    FileUtils.mkdir_p File.dirname(kept)
    Dir.mktmpdir(gem.name, File.dirname(kept)) do |tmp|
      puts "picoruby-ractor: getting #{gem.name} #{gem.commit}"
      got = system('git', 'init', '-q', "#{tmp}/#{gem}") &&
            system('git', '-C', "#{tmp}/#{gem}", 'fetch', '-q', '--depth', '1', gem.repository, gem.commit) &&
            system('git', '-C', "#{tmp}/#{gem}", '-c', 'advice.detachedHead=false', 'checkout', '-q', gem.commit)
      raise <<~TEXT unless got
        picoruby-ractor: git could not get #{gem.repository}. What it said is above.
        To build with a copy that you have already, name its directory, the one with lib/ in it: #{gem.variable}=/path/to/#{gem.name}
        Where the network works, this makes one: git clone #{gem.repository} && git -C #{gem.name} checkout #{gem.commit}
      TEXT

      File.rename("#{tmp}/#{gem}", kept)
    end
  end
  private_class_method :find, :download
end
