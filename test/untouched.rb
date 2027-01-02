# ruby test/untouched.rb PICORUBY TARGET
#
# PicoRuby and mruby are built as they are. Fails when
#   - a file of the checkout, or of a submodule, is not as its commit has it
#   - something outside the checkout was compiled with a header of this repository, or anything with a header of mruby's or
#     PicoRuby's name from elsewhere
#   - a function that one of these gems defines is one that the rest of the build defines too, or the linker swapped one
require 'open3'
pico, target = ARGV
pico = File.realpath(pico)
here = File.realpath("#{__dir__}/..")
build = "#{pico}/build/#{target}"
wrong = []

def out(*command)
  text, status = Open3.capture2e(*command)
  abort "#{command.join(' ')}: #{text}" unless status.success?
  text
end

# --- the files. What a build downloads or makes is ignored by git, or is not one that it knows
changed = out('git', '-C', pico, 'status', '--porcelain', '--untracked-files=no', '--ignore-submodules=none')
wrong += changed.lines.map { |line| "changed: #{line.strip}" }
out('git', '-C', pico, 'submodule', 'foreach', '--quiet', '--recursive', 'git status --porcelain --untracked-files=no | sed "s|^|$displaypath |"')
  .each_line { |line| wrong << "changed: #{line.strip}" }

# --- the headers
dependencies = Dir["#{build}/**/*.d"]
abort "no records of the compiler in #{build}" if dependencies.empty?
ours = ->(path) { path.start_with?("#{here}/") }
roots = ["#{pico}/mrbgems/picoruby-mruby/lib/mruby/include", *Dir["#{pico}/mrbgems/picoruby-mruby/lib/mruby/mrbgems/*/include"], *Dir["#{pico}/mrbgems/*/include"]]
theirs = roots.flat_map { |root| Dir["#{root}/**/*.h"].map { |file| [file.delete_prefix("#{root}/"), File.realpath(file)] } }.group_by(&:first).transform_values { |l| l.map(&:last) }
# the name of theirs that a header answers to, wherever it is: a copy can be in a directory of any name. One without a
# directory, as crc.h, is too common to count outside of the build and of a directory for headers
named = Hash.new do |known, header|
  parts = header.split('/')
  known[header] = [3, 2, 1].map { |n| parts.last(n).join('/') }.find do |name|
    theirs[name] && (name.include?('/') || parts[-2].include?('include') || header.start_with?("#{build}/"))
  end
end
seen = 0
lost = []
dependencies.each do |record|
  object, files = File.read(record).gsub("\\\n", ' ').split(/:\s/, 2)
  # the compiler runs in build/, and the names are as it was given them
  files = files.to_s.lines.first.to_s.split.filter_map do |f|
    File.realpath(File.expand_path(f, "#{pico}/build"))
  rescue Errno::ENOENT
    lost << "#{record}: #{f}"
    nil
  end
  source = files.find { |f| f.end_with?('.c') }
  next if source.nil?

  files.grep(/\.h\z/).each do |header|
    wrong << "#{object} was compiled with #{header}" if ours[header] && !ours[source] && !source.start_with?("#{build}/")
    name = named[header]
    next if name.nil? || ours[header]

    seen += 1
    wrong << "#{object} has #{header} for #{theirs[name].join(' or ')}" unless theirs[name].include?(header)
  end
end
abort 'no header of mruby in the records' if seen == 0
wrong += lost.map { |line| "not found: #{line}" }

# --- the functions. Of those with this name GCC puts one of its own into each object, in 32 bits
OF_GCC = /\A_*x86\.get_pc_thunk\./
defined = ->(file) { out('nm', '-g', file).lines.filter_map { |line| line.split.then { |w| w[-1].delete_prefix('_') if w[-2] =~ /\A[TDBRSV]\z/ && w[-1] !~ OF_GCC } } }
objects = Dir["#{build}/**/*.o"].reject { |file| file.start_with?("#{build}/host") }
mine, rest = objects.partition { |file| file =~ %r{/picoruby-ractor[^/]*/|/picobrick-ractor/} }
abort "no objects of these gems in #{build}" if mine.empty?
by_rest = rest.to_h { |file| [file, defined[file]] }
mine.each do |file|
  names = defined[file]
  by_rest.each { |other, theirs_defined| (names & theirs_defined).each { |name| wrong << "#{name} is in #{file} and in #{other}" } }
end
objects.each { |file| wrong << "#{file} has a function for --wrap" if out('nm', file) =~ / _{1,3}(wrap|real)_mrb/ }

puts wrong.uniq.first(40)
puts "#{target}: #{dependencies.size} compiled files, #{seen} uses of the headers of PicoRuby, #{mine.size} objects of these gems: #{wrong.empty? ? 'as they are' : "#{wrong.uniq.size} wrong"}"
exit wrong.empty?
