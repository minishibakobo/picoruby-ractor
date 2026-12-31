# ruby test/types.rb [write]
#
# The signatures and the comments in them. Needs the gems rbs, rdoc and steep.
#   - they are valid beside those of CRuby that come with rbs
#   - the comments are those of the Ruby sources; `write` puts them in
#   - every public method has a comment
#   - Steep reports the wrong lines of test/types/app.rb, and only those
Encoding.default_external = 'UTF-8'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'

ROOT = File.expand_path('..', __dir__)
Dir.chdir(ROOT)
SIGS = Dir['gems/*/sig'].sort.freeze
# The Ruby of the others is upstream's (upstream/), with its comments, or has nothing to document
DOCUMENTED = %w[picoruby-ractor picoruby-ractor-sharing].freeze
bad = []

def run(*command, **options)
  out, status = Open3.capture2e(*command, **options)
  [out, status.success?]
end

out, ok = run('rbs', *SIGS.flat_map { |dir| ['-I', dir] }, 'validate')
bad << "rbs validate:\n#{out}" unless ok

Dir.mktmpdir do |tmp|
  DOCUMENTED.each do |gem|
    source = "gems/#{gem}/mrblib"
    out, = run('rdoc', '-C', source)
    bad << "no comment:\n#{out[/The following items.*?(?=^Files:)/m]}" unless out.include?('100.00% documented') || out.include?('(0 undocumented)') && !out.match?(/\([1-9]\d* undocumented\)/)
    run('rdoc', '--ri', '--quiet', '--op', "#{tmp}/#{gem}", source)
    Dir["gems/#{gem}/sig/*.rbs"].each do |file|
      copy = "#{tmp}/#{File.basename(file)}"
      FileUtils.cp(file, copy)
      run('rbs', 'annotate', '--no-system', '--no-gems', '--no-site', '--no-home', '--dir', "#{tmp}/#{gem}", copy)
      next if File.read(copy) == File.read(file)

      ARGV[0] == 'write' ? FileUtils.cp(copy, file) : bad << "#{file}: the comments differ from the sources: ruby test/types.rb write"
    end
  end
end

Dir.chdir('test/types') do
  out, = run('steep', 'check', '--format=code', '--severity-level=information')
  told = out.scan(/^app\.rb:(\d+):/).flatten.map(&:to_i).uniq
  wrong = File.readlines('app.rb').each_with_index.filter_map { |line, i| i + 1 if line.chomp.end_with?('# wrong') }
  bad << "steep: not told #{wrong - told}, told #{told - wrong}\n#{out}" unless told.sort == wrong
  puts "steep: #{(wrong & told).size} of #{wrong.size} wrong lines told, #{(told - wrong).size} others"
end

puts bad, "#{bad.size} wrong"
exit(bad.empty?)
