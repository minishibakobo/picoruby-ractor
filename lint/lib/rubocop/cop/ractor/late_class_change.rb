module RuboCop
  module Cop
    module Ractor
      # A class goes to a Ractor when the Ractor is made. One that changes afterwards stays the old one there.
      #
      #   ractor = Ractor.new { Greeter.new.word }
      #   class Greeter                                 # bad: write it above
      #     def word = 'new'
      #   end
      #
      # Said where the same statements make the Ractor and then change a class that its block names, with no join or
      # value between. Whether the Ractor still runs then, no reading can tell.
      class LateClassChange < Base
        CHANGES = %i[class_eval module_eval class_exec define_method define_singleton_method alias_method remove_method
                     undef_method include prepend extend attr_accessor attr_reader attr_writer].freeze
        ENDS = %i[join value take].freeze

        def on_new_investigation
          super
          return if processed_source.ast.nil?

          processed_source.ast.each_node(:begin, :kwbegin) { |statements| check(statements.children) }
        end

        private

        def check(statements)
          open = [] # [the block, the names in it]
          statements.each_with_index do |statement, i|
            open.each do |block, names|
              name = changed(statement)
              next unless name && names.include?(name)
              next if statements[0...i].none? { |s| s.class_type? && s.identifier.short_name == name } && !builtin?(name)

              report(statement, "#{name} changes after the creation of a Ractor that uses it, and a running Ractor does not see the change",
                     range: statement.class_type? ? statement.identifier : statement, ractor: false) do |target|
                target.outcome(:late_class_change) if program.reached?(block, target)
              end
            end
            next open.clear if statement.each_node(:send, :block_pass).any? { |n| ends?(n) }

            started = [statement, *statement.each_descendant].select { |n| program.ractor_block?(n) }
            open.concat(started.map { |block| [block, block.each_node(:const).map(&:short_name)] })
          end
        end

        def builtin?(name) = PicoRubyRactor::Target.known_constants.include?(name.to_s)

        def ends?(node)
          return ENDS.include?(node.children.first.value) if node.block_pass_type? && node.children.first&.sym_type?

          node.send_type? && ENDS.include?(node.method_name)
        end

        def changed(node)
          return node.identifier.short_name if node.type?(:class, :module) && node.body

          call = node.any_block_type? ? node.send_node : node
          call.receiver.short_name if call.send_type? && call.receiver&.const_type? && CHANGES.include?(call.method_name)
        end
      end
    end
  end
end
