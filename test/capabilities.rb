# ruby capabilities.rb ractor_capabilities.json COMMAND...
#
# Holds the list that the build wrote against what the binary really does: every behaviour, every class method that
# is said to raise in a Ractor, the global variables, and Ractor.supports?. COMMAND runs a Ruby program: a picoruby, or a ruby for the list
# of CRuby. Each probe is a process of its own.
require 'json'
require_relative 'probe'

list = JSON.parse(File.read(ARGV.shift))
probe = Probe.new(ARGV)

wrong = Queue.new
unsure = Queue.new
jobs = RactorCapabilities::BEHAVIOURS.map do |behaviour|
  lambda do
    said = list['behaviours'][behaviour.id.to_s]
    was, line = probe.outcome(behaviour)
    wrong << "behaviour #{behaviour.id}: the list says #{said}, it is #{was} (#{line})" unless said == was
  end
end

# With so many arguments as it takes; a stub raises before it looks at them
calls = list['raises'].flat_map { |path, names| names.map { |name| [path, name] } }
calls += list['kernel_raises'].map { |name| [nil, name] }
jobs += calls.map do |path, name|
  lambda do
    to = "#{path}." if path
    call = name.end_with?('=') ? "#{to}#{name} args[0]" : "#{to}#{name}(*args)"
    line, = probe.run(<<~RUBY)
      result = Ractor.new do
        said = nil
        [0, 1, 2, 3, 4, 5].each do |n|
          args = Array.new(n) { |i| i.even? ? "x" : 1 }
          begin
            #{call}
            said = "no exception"
            break
          rescue Exception => e
            said = "raised \#{e.class}: \#{e.message}"
            break unless e.is_a?(ArgumentError)
          end
        end
        said
      end.value
      puts result
    RUBY
    # not an exception of the probe itself, which would let everything pass
    raise "broken probe: #{line}" if line.include?('outer variable')

    next if line.match?(/raised (Ractor::|NoMethodError|NotImplementedError|NameError)/)

    # it did not take the arguments, and has said nothing of the rest
    (line.match?(/raised (ArgumentError|TypeError|LocalJumpError)/) ? unsure : wrong) <<
      "#{path || 'Kernel'}.#{name}: the list says raise, it is: #{line}"
  end
end

jobs += list['own_globals'].map do |name|
  lambda do
    line, = probe.run("puts Ractor.new { #{name}; :read }.value")
    wrong << "global #{name}: the list says each Ractor has its own, it is: #{line}" unless line == 'read'
  end
end

features = list['features']
jobs << lambda do
  code = "puts #{features.keys.inspect}.map { |name| Ractor.supports?(name.to_sym) }.inspect"
  code = "require #{File.expand_path('../cruby/ractor_supports', __dir__).inspect}\n#{code}" if list['engine'] == 'ruby'
  line, = probe.run(code)
  wrong << "supports?: #{line} for #{features}" unless line == features.values.inspect
end

n = jobs.size
4.times.map { Thread.new { while (job = (jobs.shift)); job.call; end } }.each(&:join)
puts "#{list['target']}: #{n} checked, #{wrong.size} wrong, #{unsure.size} not told by the probe"
unsure.size.times { puts "  (#{unsure.pop})" }
wrong = Array.new(wrong.size) { wrong.pop }
wrong.first(40).each { |line| puts "  #{line}" }
exit(1) unless n > 0 && wrong.empty?
