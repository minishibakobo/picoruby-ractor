# ruby test/signatures.rb PICORUBY
#
# Holds the signatures against the methods that the binary has: those of sig/ in the gems, and for Ractor itself those of
# CRuby that come with rbs. A method that only one side has is an error, but for those named below. For methods in Ruby
# also how many arguments they take and which keywords.
Encoding.default_external = 'UTF-8'
require 'json'
require 'open3'
require 'rbs'
require 'tempfile'

ROOT = File.expand_path('..', __dir__)
# what the signatures have and a program can do without
NOT_HERE = %w[Ractor#receive_if Ractor._require].freeze
# what every object answers and a wrapper has to answer itself, what CRuby inherits, and the inside of the gems
HERE_ONLY = /[#.](?:==|eql\?|hash|object_id|equal\?|allocate|to_s|inspect|new)\z/
INSIDE = %w[Ractor::ActiveObject.inherited Ractor::ActiveObject::Proxy.active_object_class Ractor::Pipeline.worker_loop
            Ractor::Pipeline.token_pools Ractor::Pipeline::Stages#stages Picobrick::RactorServer#accept_loop
            Picobrick::RactorServer.accept Picobrick::RactorServer.serve].freeze
# `r.<<(obj, move: true)`: rbs has << as another name of send. And mruby names the keyword of receive otherwise here
SHAPE_APART = %w[Ractor#<< Ractor::Port#<< Ractor::Port#receive].freeze

loader = RBS::EnvironmentLoader.new
Dir["#{ROOT}/gems/*/sig"].each { |dir| loader.add(path: Pathname(dir)) }
env = RBS::Environment.from_loader(loader).resolve_type_names
builder = RBS::DefinitionBuilder.new(env: env)
own = env.class_decls.keys.select do |name|
  name.to_s.start_with?('::Ractor') || name.to_s == '::Picobrick::RactorServer'
end

probe = Tempfile.new(['signatures', '.rb'])
probe.write(<<~RUBY)
  %w[ractor-sharing ractor-active-object ractor-pipeline ractor picobrick-ractor].each { |f| begin; require f; rescue LoadError; end }
  def shape(m) = (m.parameters.map { |kind, name| [kind.to_s, name.to_s] } rescue nil)
  #{own.map { |n| n.to_s.delete_prefix('::') }.inspect}.each do |path|
    c = begin; path.split("::").inject(Object) { |a, b| a.const_get(b) }; rescue NameError; next; end
    next unless c.is_a?(Module)
    c.instance_methods(false).each { |m| puts [path, "#", m, shape(c.instance_method(m)).inspect].join("\\t") } unless path == "Ractor::MovedObject"
    c.singleton_methods(false).each { |m| puts [path, ".", m, shape(c.method(m)).inspect].join("\\t") }
    puts [path, "", "", ""].join("\\t")
    # `new` of an ActiveObject answers its Proxy
    c::Proxy.instance_methods.each { |m| puts [path, "all#", m, ""].join("\\t") } if c.const_defined?(:Proxy)
    c.instance_methods.each { |m| puts [path, "all#", m, ""].join("\\t") } unless path == "Ractor::MovedObject"
  end
RUBY
probe.close
out, = Open3.capture2(*ARGV, probe.path)
found = Hash.new { |h, k| h[k] = {} }
inherited = Set.new
out.force_encoding('UTF-8').each_line do |line|
  path, kind, name, shape = line.chomp.split("\t", 4)
  found[path]
  next inherited << "#{path}##{name}" if kind == 'all#'

  found[path]["#{path}#{kind}#{name}"] = shape unless name.to_s.empty? || name.start_with?('__')
end

bad = []
checked = 0
own.each do |type|
  path = type.to_s.delete_prefix('::')
  next if !found.key?(path) || path == 'Ractor::MovedObject'

  said = {}
  { '#' => builder.build_instance(type), '.' => builder.build_singleton(type) }.each do |kind, definition|
    definition.methods.each do |name, method|
      next unless method.defs.any? { |d| d.defined_in == type } && method.public?
      next if %i[initialize initialize_copy].include?(name)

      said["#{path}#{kind}#{name}"] = method
    end
  end
  (said.keys - found[path].keys - NOT_HERE - inherited.to_a).each { |m| bad << "#{m}: the signatures have it, the binary not" unless m.end_with?('.new', '#inspect', '#to_s') }
  (found[path].keys - said.keys - INSIDE).each { |m| bad << "#{m}: the binary has it, the signatures not" unless m.match?(HERE_ONLY) }
  (said.keys & found[path].keys).each do |m|
    checked += 1
    next if SHAPE_APART.include?(m)

    shape = JSON.parse(found[path][m]) rescue next
    next if shape.empty? || shape.any? { |kind, name| kind == 'rest' || kind == 'keyrest' || name.empty? }

    needs, takes = shape.count { |kind, _| kind == 'req' }, shape.count { |kind, _| %w[req opt].include?(kind) }
    keys = shape.select { |kind, _| kind.start_with?('key') }.map(&:last)
    said[m].method_types.each do |t|
      f = t.type
      next unless f.is_a?(RBS::Types::Function)

      most = f.required_positionals.size + f.optional_positionals.size
      other = (f.required_keywords.keys + f.optional_keywords.keys).map(&:to_s) - keys
      bad << "#{m}: #{t} but it is #{shape}" if f.required_positionals.size < needs || most > takes || other.any?
    end
  end
end
puts bad, "#{checked} methods of #{found.size} classes, #{bad.size} wrong"
exit(bad.empty?)
