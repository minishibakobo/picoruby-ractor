# Which constants a build has and which class methods a Ractor can not call, read from the sources of its gems:
# no binary is needed, so that the list of a board or of wasm can be made on any machine.
#
# A method written in C, in a gem that a Ractor's VM does not have, raises there. A Ruby method raises when it
# always comes to such a method, or to a constant that holds something unshareable; what stands in a condition
# or in a block is left out, for it may not run. A class that the Ractor's VM has from the start (Thread, for its
# backtraces) stays as it is there: what another gem adds to the class itself is missing.
require 'set'

module RactorCapabilities
  class Scan
    # The gem itself gives these to a Ractor's VM
    PROVIDED = %w[require at_exit sleep sleep_ms].freeze

    # c: { [singleton, name] => whether a Ractor's VM has it }; ruby: { [singleton, name] => Body }
    # vm: whether a Ractor's VM has the class from the start
    Entry = Struct.new(:superclass, :c, :ruby, :unshareable, :vm)
    Body = Struct.new(:calls, :safe) # calls: [kind, receiver, name]
    ROOTS = %w[Object Kernel Module Class BasicObject].freeze

    # gems: [[name, c sources, ruby sources, whether a Ractor's VM has it]]
    def initialize(core_sources, gems)
      @classes = {}
      @aliases = {} # Thread::Queue = ::Queue
      @made = [] # Ractor.make_shareable(LIST), maybe for a constant of another gem
      core_sources.each { |f| scan_c(f, true) }
      gems.each do |_, c, _, safe|
        @vars = {}
        2.times { c.each { |f| scan_c(f, safe) } } # twice: a file may use the static variable of a later one
      end
      gems.each { |_, _, ruby, safe| ruby.each { |f| scan_ruby(f, safe) } }
      @made.each { |at, constant| made_shareable(at, constant) }
    end

    def constants = (@classes.keys | @aliases.keys).sort

    # { "TCPSocket" => ["new", "open"] }: what always raises in a Ractor
    def raises
      @classes.keys.sort.to_h { |path| [path, class_methods(path).select { |m| fails?(path, true, m) }.sort] }
              .reject { |path, names| names.empty? || ROOTS.include?(path) }
              .then { |list| list.merge(@aliases.transform_values { |to| list[to] }.compact) }
    end

    # Methods without a receiver, such as eval. These two are also in the list when the build is without their gems
    def kernel
      absent = %w[binding eval].reject { |n| %w[Kernel Object].any? { |path| own(entry(path), false).include?(n) } }
      names = %w[Kernel Object].flat_map { |path| (e = @classes[path]) ? own(e, false) : [] }
      names.uniq.reject { |n| hidden?(n) || PROVIDED.include?(n) }.select { |n| fails?('Object', false, n) }.union(absent).sort
    end

    private

    def entry(path) = @classes[path] ||= Entry.new(nil, {}, {}, Set.new, false)

    def hidden?(name) = name.start_with?('_')

    def own(e, singleton) = (e.c.keys + e.ruby.keys).select { |s, _| s == singleton }.map(&:last).uniq

    def class_methods(path)
      e = @classes[path]
      names = e.superclass || !own(e, false).empty? || !own(e, true).empty? ? ['new'] : []
      until e.nil?
        names |= own(e, true)
        e = ROOTS.include?(e.superclass) ? nil : @classes[e.superclass]
      end
      names.reject { |n| hidden?(n) }
    end

    # ---- C ----

    NAME = /(?:MRB_SYM(_Q|_E|_B)?\((\w+)\)|"([^"]+)")/
    DEFINE = /
      (?:(?<var>\w+)\s*=\s*)?
      mrb_define_(?<kind>class|module|class_under|module_under)(?:_id)?\s*\(\s*mrb\s*,\s*(?<args>[^;]*);
    /x
    METHOD = /
      mrb_define_(?<kind>class_method|singleton_method|module_function|private_method|method)(?:_id)?\s*\(\s*mrb\s*,\s*
      (?<on>[\w>-]+|\(struct\s+RObject\s*\*\)\s*[\w>-]+|mrb_(?:class|module)_get_id\(\s*mrb\s*,\s*MRB_SYM\(\w+\)\s*\))\s*,\s*(?<name>MRB_SYM(?:_Q|_E|_B)?\(\w+\)|"[^"]+")
    /x

    def scan_c(file, safe)
      text = File.read(file, encoding: 'UTF-8').scrub.gsub(%r{/\*.*?\*/}m, '').gsub(%r{//[^\n]*}, '')
      # one that stands in for another while a gem starts, and goes again
      @gone = text.scan(/mrb_const_remove\([^;]*MRB_SYM\((\w+)\)/).flatten
      at = 0
      while (m = /#{DEFINE}|#{METHOD}/xo.match(text, at))
        at = m.begin(0) + 1
        at = m.end(0) if m[0].start_with?('mrb_') || m[:var]
        m[:args] ? c_class(m, safe) : c_method(m, safe)
      end
    end

    def c_class(m, safe)
      args = m[:args].split(/,\s*/)
      parent = args.shift if m[:kind].end_with?('_under')
      return if (name = c_name(args.shift.to_s)).nil? || @gone.include?(name)

      outer = parent && c_path(parent)
      return if parent && outer.nil?

      path = outer && outer != 'Object' ? "#{outer}::#{name}" : name
      e = entry(path)
      e.vm ||= safe
      e.superclass ||= c_path(args.join(',').sub(/\)\s*\z/, '')) if m[:kind].start_with?('class')
      @vars[m[:var]] = path if m[:var] && @vars
      (@core_vars ||= {})[m[:var]] = path if m[:var] && !@vars
    end

    def c_method(m, safe)
      path = c_path(m[:on].sub(/\A\(struct.*?\)\s*/, ''))
      return unless path

      name = c_name(m[:name])
      kinds = { 'method' => [false], 'private_method' => [false], 'module_function' => [true, false] }.fetch(m[:kind], [true])
      kinds.each do |singleton|
        e = entry(path)
        # a method that the VM of a Ractor also has is fine, whoever defines it again
        e.c[[singleton, name]] = e.c.fetch([singleton, name], false) || safe
      end
    end

    def c_name(text)
      m = NAME.match(text) or return
      m[3] || "#{m[2]}#{{ '_Q' => '?', '_E' => '=', '_B' => '!' }[m[1]]}"
    end

    # What a C expression stands for: a variable, mrb->kernel_module, mrb_class_get_id(mrb, MRB_SYM(IO))
    def c_path(text)
      text = text.strip
      return (@vars || {})[text] || (@core_vars || {})[text] if text.match?(/\A\w+\z/) && !text.start_with?('E_')
      return Regexp.last_match(1).split('_').map(&:capitalize).join if text =~ /\Amrb->(\w+?)_(?:class|module)\z/

      c_name(text) if text.include?('mrb_class_get') || text.include?('mrb_module_get')
    end

    # ---- Ruby ----

    def scan_ruby(file, safe)
      require 'prism'
      @safe_file = safe
      walk(Prism.parse(File.read(file, encoding: 'UTF-8')).value, [], false)
    rescue LoadError
      # an older Ruby: only the names, and no Ruby method is known to raise
      File.read(file, encoding: 'UTF-8').scan(/^(?:class|module) ([A-Z]\w*)/) { |(name)| entry(name) }
    end

    def walk(node, path, singleton)
      return if node.nil?

      case node
      when Prism::ClassNode, Prism::ModuleNode
        here = [*path, node.constant_path.slice.delete_prefix('::')]
        e = entry(here.join('::'))
        e.vm ||= @safe_file
        if node.is_a?(Prism::ClassNode) && node.superclass
          e.superclass ||= node.superclass.slice.delete_prefix('::')
        end
        walk(node.body, here, false)
      when Prism::SingletonClassNode
        on = node.expression
        walk(node.body, constant?(on) ? [on.slice.delete_prefix('::')] : path, true) if constant?(on) || on.is_a?(Prism::SelfNode)
      when Prism::DefNode
        on = singleton || !node.receiver.nil?
        return if node.receiver && !node.receiver.is_a?(Prism::SelfNode)

        entry(path.empty? ? 'Object' : path.join('::')).ruby[[on, node.name.to_s]] = Body.new(calls_of(node.body), @safe_file)
      when Prism::AliasMethodNode
        body = Body.new([[:self, node.old_name.slice.delete_prefix(':')]], @safe_file)
        entry(path.empty? ? 'Object' : path.join('::')).ruby[[singleton, node.new_name.slice.delete_prefix(':')]] = body
      when Prism::ConstantWriteNode, Prism::InstanceVariableWriteNode, Prism::ClassVariableWriteNode
        entry(path.empty? ? 'Object' : path.join('::')).unshareable << node.name.to_s if shareable?(node.value) == false
        if node.is_a?(Prism::ConstantWriteNode) && constant?(node.value)
          @aliases[[*path, node.name].join('::')] ||= node.value.slice.delete_prefix('::')
        end
      else
        if node.is_a?(Prism::CallNode) && node.name == :freeze && node.receiver.is_a?(Prism::ConstantReadNode)
          entry(path.empty? ? 'Object' : path.join('::')).unshareable.delete(node.receiver.name.to_s) # LIST.freeze
        elsif node.is_a?(Prism::CallNode) && node.name == :make_shareable && node.receiver&.slice&.delete_prefix('::') == 'Ractor'
          constant = node.arguments&.arguments&.first
          # with copy: true the constant stays as it is
          @made << [path.join('::'), constant.slice.delete_prefix('::')] if constant?(constant) && node.arguments.arguments.size == 1
        end
        node.compact_child_nodes.each { |child| walk(child, path, singleton) }
      end
    end

    # As Ruby finds a constant: LIST in the scopes around the call, Response::LIST in the class of that name
    def made_shareable(at, constant)
      outer, _, name = constant.rpartition('::')
      owner = outer.empty? ? owner_of(name, at) : lookup(outer, at)
      @classes[owner].unshareable.delete(name) if owner.is_a?(String)
    end

    # true, false, or nil when it can not be told
    def shareable?(node)
      case node
      when Prism::StringNode, Prism::InterpolatedStringNode, Prism::ArrayNode, Prism::HashNode then false
      when Prism::CallNode
        return false if node.name == :new && %w[Array Hash String].include?(node.receiver&.slice)
        return unless node.name == :freeze && node.receiver

        case (inner = node.receiver)
        when Prism::StringNode then true
        when Prism::ArrayNode then inner.elements.any? { |e| shareable?(e) == false } ? false : nil
        end
      end
    end

    # What a method always comes to
    def calls_of(node, list = [])
      if (branches = both_branches(node))
        list << [:both, *branches.map { |branch| calls_of(branch) }]
      end
      case node
      when nil, Prism::IfNode, Prism::UnlessNode, Prism::CaseNode, Prism::AndNode, Prism::OrNode, Prism::WhileNode,
           Prism::UntilNode, Prism::BlockNode, Prism::LambdaNode, Prism::DefNode, Prism::RescueModifierNode
        first = node.predicate if node.respond_to?(:predicate)
        first = node.left if node.is_a?(Prism::AndNode) || node.is_a?(Prism::OrNode)
        calls_of(first, list) if first
      when Prism::BeginNode
        node.rescue_clause ? nil : node.compact_child_nodes.each { |c| calls_of(c, list) }
      when Prism::StatementsNode
        node.body.each do |statement|
          calls_of(statement, list)
          break if leaves?(statement)
        end
      else
        list << [:super] if node.is_a?(Prism::SuperNode) || node.is_a?(Prism::ForwardingSuperNode)
        case node
        when Prism::ConstantReadNode, Prism::InstanceVariableReadNode, Prism::ClassVariableReadNode
          list << [:const, node.name.to_s]
        end
        list << [:class, 'Regexp', 'compile'] if node.is_a?(Prism::RegularExpressionNode)
        if node.is_a?(Prism::CallNode) && !node.safe_navigation?
          to = node.receiver
          list << [:self, node.name.to_s] if to.nil? || to.is_a?(Prism::SelfNode)
          list << [:class, to.slice.delete_prefix('::'), node.name.to_s] if constant?(to)
        end
        node.compact_child_nodes.each { |c| calls_of(c, list) }
      end
      list
    end

    def both_branches(node)
      return unless node.is_a?(Prism::IfNode) && node.statements

      # the Prism that comes with Ruby 3.3 has the older name
      other = node.respond_to?(:subsequent) ? node.subsequent : node.consequent
      [node.statements, other.statements] if other.is_a?(Prism::ElseNode)
    end

    def constant?(node) = node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)

    # A condition with a return in it: what follows may not run
    def leaves?(node)
      return true if node.is_a?(Prism::ReturnNode)
      return false if node.is_a?(Prism::DefNode) || node.is_a?(Prism::LambdaNode)

      node.compact_child_nodes.any? { |c| leaves?(c) }
    end

    # ---- both ----

    # Whether the method always raises in a Ractor. `on` is the class of the receiver, `from` where to look.
    def fails?(on, singleton, name, from = on, seen = Set.new)
      return false unless seen.add?([on, singleton, name, from])

      path = from
      while path && (e = @classes[path]) && !(singleton && ROOTS.include?(path) && path != on)
        key = [singleton, name]
        if e.vm
          safe = e.c[key] || e.ruby[key]&.safe
          # IO.open and the like come to new
          return singleton && name == 'open' && fails?(on, true, 'new', on, seen) if safe
          return false if singleton && name == 'new' && path == on
          return true if singleton && (e.c.key?(key) || e.ruby[key])
          return false if name == 'initialize' && (e.c.key?(key) || e.ruby[key]) # not added there
        end
        return calls_fail?(e.ruby[key].calls, on, singleton, name, path, seen) if e.ruby[key]
        return !e.c[key] if e.c.key?(key)

        path = e.superclass || (path == 'Object' || singleton ? nil : 'Object')
      end
      return fails?(on, false, 'initialize', on, seen) if singleton && name == 'new'
      return fails?('Kernel', false, name, 'Kernel', seen) if on != 'Kernel' && @classes.key?('Kernel') && name != 'initialize'

      false
    end

    def calls_fail?(calls, on, singleton, name, at, seen)
      calls.any? do |kind, to, method|
        case kind
        when :both then [to, method].all? { |branch| calls_fail?(branch, on, singleton, name, at, seen) }
        when :self then !PROVIDED.include?(to) && fails?(on, singleton, to, on, seen)
        when :super
          up = @classes[at].superclass
          up && fails?(on, singleton, name, up, seen)
        when :class then (path = lookup(to, at)) && fails?(path, true, method, path, seen)
        when :const then (singleton || !to.match?(/\A@\w/)) && owner_of(to, at)
        end
      end
    end

    def scopes(at) = at.split('::').then { |parts| parts.size.downto(1).map { |n| parts.first(n).join('::') } }

    def lookup(name, at) = [*scopes(at).map { |s| "#{s}::#{name}" }, name].find { |path| @classes.key?(path) }

    # ENV is made in C, and holds an object that is not shareable
    def owner_of(name, at) = (name == 'ENV' && @classes.key?('ENVClass')) || [*scopes(at), 'Object'].find { |path| (e = @classes[path]) && !e.vm && e.unshareable.include?(name) }
  end
end
