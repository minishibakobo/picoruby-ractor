# ruby test/documents.rb PICORUBY
#
# Runs the examples in the comments of the gems and in the documents, and holds each `# => value` and `# raises Class`
# against what happens. An example without either is only run in the documents' own checks of their steps.
Encoding.default_external = 'UTF-8'
require 'open3'
require 'tempfile'
require 'timeout'

ROOT = File.expand_path('..', __dir__)
HEAD = <<~RUBY
  %w[ractor ractor-sharing].each { |f| begin; require f; rescue LoadError; end }
  def __is(line, text, value) = (puts "\#{line}: \#{text} but it is \#{value.inspect}" unless value.inspect == text)
RUBY

blocks = Dir["#{ROOT}/gems/{picoruby-ractor,picoruby-ractor-sharing}/mrblib/*.rb"].flat_map do |file|
  found = []
  File.readlines(file).each_with_index do |line, i|
    code = line[/\A\s*#   (.*)/m, 1]
    code ? (found << [file, i + 1, []] unless found.last&.last&.last == :open) : (found.last&.last&.delete(:open); next)
    found.last.last.delete(:open)
    found.last.last.push(code, :open)
  end
  found.map { |f, at, lines| [f, at, (lines - [:open]).join] }
end
blocks += Dir["#{ROOT}/{README.md,docs/*.md}"].flat_map do |file|
  text = File.read(file)
  text.to_enum(:scan, /^```ruby\n(.*?)^```/m).map { m = Regexp.last_match; [file, text[0...m.begin(1)].count("\n") + 1, m[1]] }
end

ran = 0
bad = blocks.filter_map do |file, at, code|
  # an example in the main Ractor may go on after a line that raises
  lines = code.lines.map.with_index do |line, i|
    case line
    when /\A(\s*)(?:p )?(.*?)\s+# => (.*)\n?\z/
      indent, expression, value = $1, $2, $3
      next line if value.start_with?('#<')

      name = expression[/\A(\w+) = /, 1]
      "#{indent}#{"#{expression}; " if name}__is(#{at + i}, #{value.sub(/ \.\.\..*/, '').inspect}, (#{name || expression}))\n"
    when /\A(\s*)(.*?)\s+# raises ([\w:]+)/
      "#{$1}begin; #{$2}; puts \"#{at + i}: no #{$3}\"; rescue #{$3}; end\n"
    else line
    end
  end
  next if lines.join == code

  program = Tempfile.new(['example', '.rb'])
  program.write(HEAD, lines.join)
  program.close
  out, err, status = Timeout.timeout(30) { Open3.capture3(*ARGV, program.path) }
  ran += 1
  "#{file.delete_prefix("#{ROOT}/")}:#{at}\n#{out}#{err}" unless status.success? && out.empty?
end
puts bad, "#{ran} examples, #{bad.size} wrong"
exit(bad.empty?)
