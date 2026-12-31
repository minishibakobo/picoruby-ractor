# Where a Ractor of this gem may do something else than one of CRuby: the one place that says so.
#
# The build writes what `outcome` gives for its settings into ractor_capabilities.json, which the lint reads.
# test/capabilities.rb runs each `probe` on the binary and holds the file against what really happens.
#
#   ok      as the program says
#   raise   always ends in an exception
#   differ  no exception, another result
#   stall   may stop other Ractors, or wait for ever, depending on what else runs
#
# A probe prints one line. `expect` is what it prints where the outcome is ok.
module RactorCapabilities
  Behaviour = Struct.new(:id, :expect, :outcome, :probe, keyword_init: true)

  BEHAVIOURS = [
    Behaviour.new(id: :global_variable, expect: '1', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      $setting = 1
      puts Ractor.new { $setting }.value
    RUBY
    # defined? does not read it, and CRuby raises all the same
    Behaviour.new(id: :global_variable_defined, expect: 'fine', outcome: ->(_) { :ok }, probe: <<~'RUBY'),
      $setting = 1
      puts Ractor.new { seen = defined?($setting); "fine" }.value
    RUBY
    Behaviour.new(id: :unshareable_constant, expect: '[1]', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      LIST = [1]
      puts Ractor.new { LIST.inspect }.value
    RUBY
    Behaviour.new(id: :frozen_string_literal_comment, expect: 'text', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      # frozen_string_literal: true
      TEXT = "text"
      puts Ractor.new { TEXT.to_s }.value
    RUBY
    Behaviour.new(id: :shareable_constant_value_comment, expect: '[1]', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      # shareable_constant_value: literal
      LIST = [1]
      puts Ractor.new { LIST.inspect }.value
    RUBY
    Behaviour.new(id: :regexp_constant, expect: 'read', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      PATTERN = /a/
      puts Ractor.new { PATTERN; "read" }.value
    RUBY
    # also with share: :frozen, which moves the contents only: the object that a program has stays where it is
    Behaviour.new(id: :frozen_identity, expect: 'true', outcome: ->(_) { :differ }, probe: <<~'RUBY'),
      TEXT = "text".freeze
      puts Ractor.new(TEXT) { |text| text }.value.equal?(TEXT)
    RUBY
    Behaviour.new(id: :frozen_identity_inside, expect: 'true', outcome: ->(_) { :differ }, probe: <<~'RUBY'),
      TEXT = "text".freeze
      puts Ractor.new(TEXT) { |text| text.equal?(TEXT) }.value
    RUBY
    Behaviour.new(id: :late_class_change, expect: 'new', outcome: ->(_) { :differ }, probe: <<~'RUBY'),
      class Greeter
        def word = "old"
      end
      ractor = Ractor.new { Ractor.receive; Greeter.new.word }
      class Greeter
        def word = "new"
      end
      ractor << :go
      puts ractor.value
    RUBY
    # require does nothing there. The gems of the build are loaded anyway; a file is not, unless the main Ractor did
    Behaviour.new(id: :require_file_inside, expect: '1', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      path = "#{File.dirname(__FILE__)}/loaded_later.rb"
      File.open(path, "w") { |f| f.write("module LoadedLater; def self.one = 1; end") }
      puts Ractor.new(path) { |file| require file; LoadedLater.one }.value
    RUBY
    Behaviour.new(id: :require_gem_inside, expect: 'true', outcome: ->(_) { :ok }, probe: <<~'RUBY'),
      puts Ractor.new { require "json"; JSON.parse("[1]") == [1] }.value
    RUBY
    Behaviour.new(id: :send_io, expect: 'File', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      ractor = Ractor.new { Ractor.receive.class }
      ractor << File.open("/dev/null")
      puts ractor.value
    RUBY
    # picoruby-ractor-socket has files and sockets move
    Behaviour.new(id: :move_io, expect: 'File', outcome: ->(c) { c.gem?('picoruby-ractor-socket') ? :ok : :raise }, probe: <<~'RUBY'),
      ractor = Ractor.new { Ractor.receive.class }
      ractor.send(File.open("/dev/null"), move: true)
      puts ractor.value
    RUBY
    Behaviour.new(id: :send_socket, expect: 'UDPSocket', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      require "socket" if RUBY_ENGINE == "ruby"
      ractor = Ractor.new { Ractor.receive.class }
      ractor << UDPSocket.new
      puts ractor.value
    RUBY
    Behaviour.new(id: :move_socket, expect: 'TCPServer', outcome: ->(c) { c.gem?('picoruby-ractor-socket') ? :ok : :raise }, probe: <<~'RUBY'),
      require "socket" if RUBY_ENGINE == "ruby"
      ractor = Ractor.new { Ractor.receive.class }
      ractor.send(TCPServer.new("127.0.0.1", 0), move: true)
      puts ractor.value
    RUBY
    Behaviour.new(id: :send_proc, expect: '1', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      ractor = Ractor.new { Ractor.receive.call }
      ractor << proc { 1 }
      puts ractor.value
    RUBY
    Behaviour.new(id: :move_proc, expect: '1', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      ractor = Ractor.new { Ractor.receive.call }
      ractor.send(proc { 1 }, move: true)
      puts ractor.value
    RUBY
    Behaviour.new(id: :send_hash_with_block, expect: '1', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      ractor = Ractor.new { Ractor.receive[:none] }
      ractor << Hash.new { 1 }
      puts ractor.value
    RUBY
    Behaviour.new(id: :value_proc, expect: '1', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      puts Ractor.new { proc { 1 } }.value.call
    RUBY
    Behaviour.new(id: :value_io, expect: 'File', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      puts Ractor.new { File.open("/dev/null") }.value.class
    RUBY
    # The classes, the constants and the methods of the program are the main Ractor's
    Behaviour.new(id: :change_class_inside, expect: 'done', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      class Shop; end
      puts Ractor.new { Shop.define_method(:open) { true }; "done" }.value
    RUBY
    Behaviour.new(id: :define_class_inside, expect: 'done', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      puts Ractor.new { class Shop; def open = true; end; "done" }.value
    RUBY
    Behaviour.new(id: :define_method_inside, expect: 'done', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      puts Ractor.new { def open_now = true; "done" }.value
    RUBY
    Behaviour.new(id: :constant_write_inside, expect: 'done', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      puts Ractor.new { RATE = 1; "done" }.value
    RUBY
    Behaviour.new(id: :class_variable_write_inside, expect: '1', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      class Shop; def self.open = @@open = 1; end
      puts Ractor.new { Shop.open }.value
    RUBY
    Behaviour.new(id: :class_ivar_write_inside, expect: '1', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      class Shop; def self.open = @open = 1; end
      puts Ractor.new { Shop.open }.value
    RUBY
    # The block's self is the Ractor
    Behaviour.new(id: :ractor_ivar_write, expect: '1', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      puts Ractor.new { @open = 1 }.value
    RUBY
    # What was moved away raises: when it is asked something, and in the C of a method
    Behaviour.new(id: :moved_receiver, expect: '3', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      text = "abc".dup
      Ractor.new { Ractor.receive }.send(text, move: true)
      puts text.size
    RUBY
    Behaviour.new(id: :moved_argument, expect: 'to abc', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      text = "abc".dup
      Ractor.new { Ractor.receive }.send(text, move: true)
      puts "to " + text
    RUBY
    # The same for a reference that is left in another object (g.ractor moved:)
    Behaviour.new(id: :moved_element, expect: 'to abc', outcome: ->(c) { c.moves_checked? ? :raise : :differ }, probe: <<~'RUBY'),
      texts = ["abc".dup]
      Ractor.new { Ractor.receive }.send(texts[0], move: true)
      puts "to " + texts[0]
    RUBY
    Behaviour.new(id: :moved_splat, expect: '2', outcome: ->(_) { :differ }, probe: <<~'RUBY'),
      list = [1, 2]
      Ractor.new { Ractor.receive }.send(list, move: true)
      puts [*list].size
    RUBY
    Behaviour.new(id: :wait_for_itself, expect: 'done', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      Ractor.current.join
      puts "done"
    RUBY
    Behaviour.new(id: :value_singleton, expect: 'true', outcome: ->(_) { :differ }, probe: <<~'RUBY'),
      puts Ractor.new { thing = Object.new; def thing.name = 1; thing }.value.respond_to?(:name)
    RUBY
    Behaviour.new(id: :send_method, expect: '1', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      puts Ractor.new(1.method(:to_s)) { |m| m.call }.value
    RUBY
    Behaviour.new(id: :method_as_block, expect: '1', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      puts Ractor.new(&1.method(:to_s)).value
    RUBY
    Behaviour.new(id: :thread_inside, expect: '[1]', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      puts Ractor.new { seen = []; Thread.new { seen << 1 }; sleep 0.05; seen.inspect }.value
    RUBY
    Behaviour.new(id: :at_exit_inside, expect: 'ok', outcome: ->(_) { :raise }, probe: <<~'RUBY'),
      puts Ractor.new { at_exit { 1 }; "ok" }.value
    RUBY
  ]

  # The constants that every program has. Where the outcome is not that of CRuby it can also be the better one:
  # the standard streams can be read here and not there.
  { ENV: :raise, ARGV: :raise, STDIN: :ok, STDOUT: :ok, STDERR: :ok, TOPLEVEL_BINDING: :raise }.each do |name, outcome|
    BEHAVIOURS << Behaviour.new(id: :"constant_#{name}", expect: 'read', outcome: ->(_) { outcome }, probe: <<~RUBY)
      puts Ractor.new { #{name}; "read" }.value
    RUBY
  end

  # Blocks that a C function calls: a wait in one holds the VM, and all Ractors that share it. With one thread
  # for all nobody could end the wait, and the gem raises.
  WAIT = ->(c) { c.threads ? (c.vms > 0 ? :stall : :ok) : :raise }
  WAITS = { 'Hash.new' => 'Hash.new { |_, _| Ractor.receive }[1]', 'Array.new' => 'Array.new(1) { Ractor.receive }',
            'sort' => '[2, 1].sort { |a, b| Ractor.receive; a <=> b }' }.freeze
  WAITS.each do |name, code|
    BEHAVIOURS << Behaviour.new(id: :"wait_in_#{name}", expect: 'done', outcome: WAIT, probe: <<~RUBY)
      # A new Ractor goes to the VM with the fewest: with one filler less than VMs the sender meets its receiver
      7.times do |fillers|
        waiting = Ractor.new { #{code}; :done }
        fill = Array.new(fillers) { Ractor.new { Ractor.receive } }
        sender = Ractor.new(waiting) do |to|
          sleep 0.02
          begin
            2.times { to << 1 }
          rescue Ractor::ClosedError
          end
        end
        waiting.join
        fill.each { |ractor| ractor << 1 }
        [*fill, sender].each(&:join)
      end
      puts "done"
    RUBY
  end
end
