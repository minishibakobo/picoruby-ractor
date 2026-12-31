module RuboCop
  module Cop
    module Ractor
      # A class or a method that a Ractor of the environment does not have: the C of its gem keeps something in static
      # variables, or the build is without the gem.
      #
      #   Ractor.new { TCPSocket.new(host, port) }                                    # bad where sockets are not there
      #   Ractor.new { TCPSocket.new(host, port) if Ractor.supports?(:socket) }       # good
      class Unavailable < Base
        def on_send(node)
          to = node.receiver
          return on_plain_call(node) if to.nil?
          return unless to.const_type? && !program.defines?(to.short_name)

          path = to.source.delete_prefix('::')
          name = node.method_name
          report(node, "#{path}.#{name} cannot be used inside a Ractor", range: call_range(node)) do |target|
            next :raise if absent?(path, target) || target.raises?(path, name)

            target.outcome(:thread_inside) if path == 'Thread' && name == :new
          end
        end

        def on_regexp(node)
          report(node, 'A regular expression cannot be used inside a Ractor') { |target| :raise if target.raises?('Regexp', :compile) || target.missing?('Regexp') }
        end

        # One that other environments have and this build does not; on_send looks at the receivers
        def on_const(node)
          return if node.parent&.const_type? || (node.parent&.send_type? && node.parent.receiver.equal?(node)) || (node.namespace && !node.namespace.const_type? && !node.namespace.cbase_type?)

          path = node.source.delete_prefix('::')
          return if node.parent&.defined_type?

          report(node, "#{path} cannot be used inside a Ractor") { |target| :raise if absent?(path, target) }
        end

        private

        # A name that no list has may come from another file of the program
        def absent?(path, target)
          target.missing?(path) && !program.defines?(path.split('::').first) &&
            PicoRubyRactor::Target.known_constants.include?(path)
        end

        def call_range(node) = node.receiver.source_range.join(node.loc.selector || node.source_range)

        def on_plain_call(node)
          name = node.method_name
          return if program.method_here?(name)

          if name == :require && node.first_argument&.str_type? && node.first_argument.value.match?(%r{\A\.{0,2}/})
            return report(node, 'require does not load a file inside a Ractor') { |target| target.outcome(:require_file_inside) }
          end
          return report(node, 'at_exit can only be used in the main Ractor') { |target| target.outcome(:at_exit_inside) } if name == :at_exit

          report(node, "#{name} cannot be used inside a Ractor", range: node.loc.selector || node) { |target| :raise if target.kernel_raises?(name) }
        end
      end
    end
  end
end
