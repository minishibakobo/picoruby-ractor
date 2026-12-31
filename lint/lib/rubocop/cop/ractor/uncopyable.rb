module RuboCop
  module Cop
    module Ractor
      # An IO or a Proc as a message or as the value of a Ractor. CRuby can move an IO, and gives a value of any kind.
      #
      #   ractor << File.open(path)          # bad
      #   ractor << path                     # good
      #
      # Said only where the receiver is a Ractor or a Port by what this file shows, and the object is made on the spot
      # or by the only write of a local variable.
      class Uncopyable < Base
        KINDS = { io: %w[IO File], socket: %w[TCPSocket TCPServer UDPSocket UNIXSocket UNIXServer] }.freeze

        def on_send(node)
          if node.method?(:value) && node.arguments.empty?
            on_value(node)
          elsif PicoRubyRactor::Program.new(nil).ractor_new?(node)
            node.arguments.each { |argument| check(argument, false) unless argument.hash_type? || argument.block_pass_type? }
            on_method_as_block(node.last_argument)
          elsif %i[send <<].include?(node.method_name) && node.first_argument && program.ractor_object?(node.receiver)
            check(node.first_argument, move?(node))
          end
        end

        private

        def move?(node) = node.last_argument.hash_type? && node.last_argument.pairs.any? { |p| p.key.value == :move && p.value.true_type? }

        def check(node, move)
          return node.children.each { |child| check(child, move) } if node.array_type?

          kind, word = kind_of(node)
          return unless kind

          id = kind == :hash ? :send_hash_with_block : :"#{move ? 'move' : 'send'}_#{kind}"
          report(node, "#{word} cannot be #{move ? 'moved' : 'copied'} to another Ractor", ractor: false) { |target| target.outcome(id) }
        end

        def on_value(node)
          block = program.value_of(node.receiver)
          return unless program.ractor_block?(block)

          last = block.body&.begin_type? ? block.body.children.last : block.body
          return on_singleton(node, block, last) if last&.lvar_type? && singleton?(block, last)

          kind, word = kind_of(last) if last
          return unless %i[io proc].include?(kind)

          report(node, "#{word} cannot be received with value", ractor: false) { |target| target.outcome(:"value_#{kind}") }
        end

        # `def thing.name`: the copy comes without it
        def singleton?(block, last)
          block.each_descendant(:defs).any? { |method| method.receiver == last }
        end

        def on_singleton(node, _block, last)
          report(node, "#{last.source} loses its singleton methods when it is received with value", ractor: false) { |target| target.outcome(:value_singleton) }
        end

        # Ractor.new(&thing.method(:name))
        def on_method_as_block(argument)
          return unless argument&.block_pass_type? && method_object?(argument.children.first)

          report(argument, 'A Method cannot be the block of a Ractor', ractor: false) { |target| target.outcome(:method_as_block) }
        end

        def method_object?(node) = node&.send_type? && node.method?(:method) && node.receiver && node.arguments.one?

        def kind_of(node)
          value = program.value_of(node) or return
          return [:method, 'A Method'] if method_object?(value) && value.first_argument.sym_type?
          return [:io, value.source] if value.gvar_type? && %i[$stdin $stdout $stderr].include?(value.children.first)

          if value.any_block_type?
            call = value.send_node
            return [:proc, 'A Proc'] if call.receiver.nil? && %i[proc lambda].include?(call.method_name)
            return [:proc, 'A Proc'] if call.lambda_literal?

            [:hash, 'A Hash with a block'] if call.method?(:new) && call.receiver&.source == 'Hash'
          elsif value.send_type? && value.receiver&.const_type? && %i[new open].include?(value.method_name)
            name = value.receiver.source.delete_prefix('::')
            kind = KINDS.keys.find { |k| KINDS[k].include?(name) }
            [kind, "#{name == 'IO' ? 'An' : 'A'} #{name}"] if kind && !program.defines?(name)
          end
        end
      end
    end
  end
end
