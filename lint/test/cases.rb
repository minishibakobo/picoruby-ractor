# Whole programs, each for one thing the lint says. `good` is the line it prints where all is fine; the lint has to say
# error where it raises, warning where it prints something else or stands still, and nothing where it prints `good`.
Case = Struct.new(:name, :cop, :good, :code)

CASES = [
  Case.new('global', 'GlobalVariable', '1', <<~'RUBY'),
    $setting = 1
    puts Ractor.new { $setting }.value
  RUBY
  Case.new('global in a method', 'GlobalVariable', '1', <<~'RUBY'),
    $setting = 1
    def setting = $setting
    def twice_removed = setting
    puts Ractor.new { twice_removed }.value
  RUBY
  Case.new('own global', nil, 'false', <<~'RUBY'),
    puts Ractor.new { $stdout.nil? }.value
  RUBY
  Case.new('global as an argument', nil, '1', <<~'RUBY'),
    $setting = 1
    puts Ractor.new($setting) { |s| s }.value
  RUBY
  Case.new('list', 'UnshareableConstant', '1', <<~'RUBY'),
    LIST = [1]
    puts Ractor.new { LIST.first }.value
  RUBY
  Case.new('frozen list', nil, '1', <<~'RUBY'),
    LIST = [1].freeze
    puts Ractor.new { LIST.first }.value
  RUBY
  Case.new('frozen list of strings', 'UnshareableConstant', 'a', <<~'RUBY'),
    LIST = ["a"].freeze
    puts Ractor.new { LIST.first }.value
  RUBY
  Case.new('string under the magic comment', 'UnshareableConstant', 'text', <<~'RUBY'),
    # frozen_string_literal: true
    TEXT = "text"
    puts Ractor.new { TEXT.to_s }.value
  RUBY
  Case.new('constant of a class', 'UnshareableConstant', '1', <<~'RUBY'),
    class Shop
      GOODS = { apple: 1 }
      def self.price = GOODS[:apple]
    end
    puts Ractor.new { Shop.price }.value
  RUBY
  Case.new('ENV', 'UnshareableConstant', 'read', <<~'RUBY'),
    puts Ractor.new { ENV["PATH"]; "read" }.value
  RUBY
  Case.new('STDOUT', 'UnshareableConstant', 'read', <<~'RUBY'),
    puts Ractor.new { STDOUT; "read" }.value
  RUBY
  Case.new('regexp', 'Unavailable', '0', <<~'RUBY'),
    puts Ractor.new { "cat" =~ /c/ }.value
  RUBY
  Case.new('udp socket', 'Unavailable', 'open', <<~'RUBY'),
    require "socket" if RUBY_ENGINE == "ruby"
    puts Ractor.new { UDPSocket.new.close; "open" }.value
  RUBY
  Case.new('tcp socket', 'Unavailable', 'open', <<~'RUBY'),
    require "socket" if RUBY_ENGINE == "ruby"
    puts Ractor.new { TCPServer.new("127.0.0.1", 0).close; "open" }.value
  RUBY
  Case.new('socket behind supports?', nil, 'fine', <<~'RUBY'),
    require "socket" if RUBY_ENGINE == "ruby"
    puts Ractor.new { UDPSocket.new.close if Ractor.supports?(:socket); "fine" }.value
  RUBY
  Case.new('socket behind a return', nil, 'fine', <<~'RUBY'),
    require "socket" if RUBY_ENGINE == "ruby"
    def look
      return "fine" unless Ractor.supports?(:socket)

      UDPSocket.new.close
      "fine"
    end
    puts Ractor.new { look }.value
  RUBY
  Case.new('supports? the wrong way round', 'Unavailable', 'fine', <<~'RUBY'),
    puts Ractor.new { Ractor.supports?(:regexp) ? "fine" : Regexp.new("a").class && "fine" }.value
  RUBY
  Case.new('directory', 'Unavailable', 'read', <<~'RUBY'),
    puts Ractor.new { Dir.pwd; "read" }.value
  RUBY
  Case.new('eval', 'Unavailable', '3', <<~'RUBY'),
    puts Ractor.new { eval("1 + 2") }.value
  RUBY
  Case.new('thread', 'Unavailable', '[1]', <<~'RUBY'),
    puts Ractor.new { seen = []; Thread.new { seen << 1 }; sleep 0.05; seen.inspect }.value
  RUBY
  Case.new('at_exit', 'Unavailable', 'fine', <<~'RUBY'),
    puts Ractor.new { at_exit { 1 }; "fine" }.value
  RUBY
  Case.new('file to a Ractor', 'Uncopyable', 'File', <<~'RUBY'),
    ractor = Ractor.new { Ractor.receive.class }
    ractor << File.open("/dev/null")
    puts ractor.value
  RUBY
  Case.new('file moved to a Ractor', 'Uncopyable', 'File', <<~'RUBY'),
    ractor = Ractor.new { Ractor.receive.class }
    file = File.open("/dev/null")
    ractor.send(file, move: true)
    puts ractor.value
  RUBY
  Case.new('proc to a port', 'Uncopyable', 'Proc', <<~'RUBY'),
    port = Ractor::Port.new
    port << [1, proc { 1 }]
    puts port.receive.last.class
  RUBY
  Case.new('proc as an argument', 'Uncopyable', '1', <<~'RUBY'),
    puts Ractor.new(-> { 1 }) { |f| f.call }.value
  RUBY
  Case.new('proc as the value', 'Uncopyable', '1', <<~'RUBY'),
    puts Ractor.new { proc { 1 } }.value.call
  RUBY
  Case.new('port as an argument', nil, 'true', <<~'RUBY'),
    port = Ractor::Port.new
    puts Ractor.new(port) { |to| to }.value.equal?(port)
  RUBY
  Case.new('identity', 'FrozenIdentity', 'true', <<~'RUBY'),
    NAME = "name".freeze
    puts Ractor.new(NAME) { |name| name.equal?(NAME) }.value
  RUBY
  Case.new('equality', nil, 'true', <<~'RUBY'),
    NAME = "name".freeze
    puts Ractor.new(NAME) { |name| name == NAME }.value
  RUBY
  Case.new('late change', 'LateClassChange', 'new', <<~'RUBY'),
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
  Case.new('change after the end', nil, 'old', <<~'RUBY'),
    class Greeter
      def word = "old"
    end
    said = Ractor.new { Greeter.new.word }.value
    class Greeter
      def word = "new"
    end
    puts said
  RUBY
  Case.new('class change inside', 'ClassChange', 'done', <<~'RUBY'),
    class Shop; end
    puts Ractor.new { Shop.define_method(:open) { true }; "done" }.value
  RUBY
  Case.new('builtin class inside', 'ClassChange', 'done', <<~'RUBY'),
    puts Ractor.new { String.class_eval { def shout = upcase }; "done" }.value
  RUBY
  Case.new('class_eval that only reads', nil, 'Shop', <<~'RUBY'),
    class Shop; end
    puts Ractor.new { Shop.class_eval { new.class } }.value
  RUBY
  Case.new('writer of a class', 'ClassChange', '1', <<~'RUBY'),
    class Shop
      class << self
        attr_accessor :rate
      end
    end
    puts Ractor.new { Shop.rate = 1 }.value
  RUBY
  Case.new('class instance variable', 'ClassChange', '1', <<~'RUBY'),
    class Shop; def self.open = @open = 1; end
    puts Ractor.new { Shop.open }.value
  RUBY
  Case.new('class instance variable set', nil, '1', <<~'RUBY'),
    class Shop; def self.rate = @rate ||= 1; end
    Shop.rate
    puts Ractor.new { Shop.rate }.value
  RUBY
  Case.new('instance variable', nil, '1', <<~'RUBY'),
    class Shop; def open = @open = 1; end
    puts Ractor.new { own = Shop.new; own.open }.value
  RUBY
  Case.new('instance variable of the Ractor', 'ClassChange', '1', <<~'RUBY'),
    puts Ractor.new { @open = 1 }.value
  RUBY
  Case.new('class variable', 'ClassChange', '1', <<~'RUBY'),
    class Shop; def self.open = @@open = 1; end
    puts Ractor.new { Shop.open }.value
  RUBY
  Case.new('constant written', 'ClassChange', 'done', <<~'RUBY'),
    puts Ractor.new { RATE = 1; "done" }.value
  RUBY
  Case.new('class defined inside', 'ClassChange', 'done', <<~'RUBY'),
    puts Ractor.new { class Shop; def open = true; end; "done" }.value
  RUBY
  Case.new('method defined inside', 'ClassChange', '1', <<~'RUBY'),
    puts Ractor.new { def one = 1; one }.value
  RUBY
  Case.new('class of its own', nil, '3', <<~'RUBY'),
    puts Ractor.new { own = Class.new { def one = 1 }; own.define_method(:two) { 2 }; own.new.one + own.new.two }.value
  RUBY
  Case.new('moved, then asked', 'UseAfterMove', '3', <<~'RUBY'),
    ractor = Ractor.new { Ractor.receive }
    text = "abc".dup
    ractor.send(text, move: true)
    puts text.size
  RUBY
  Case.new('moved, then added', 'UseAfterMove', 'to abc', <<~'RUBY'),
    text = "abc".dup
    Ractor.new { Ractor.receive }.send(text, move: true)
    puts "to " + text
  RUBY
  Case.new('moved, then splatted', 'UseAfterMove', '2', <<~'RUBY'),
    ractor = Ractor.new { Ractor.receive }
    list = [1, 2]
    ractor.send(list, move: true)
    puts [*list].size
  RUBY
  Case.new('moved, then written anew', nil, '1', <<~'RUBY'),
    ractor = Ractor.new { Ractor.receive }
    list = [1, 2]
    size = list.size
    ractor.send(list, move: true)
    other = [size]
    puts other.size
  RUBY
  Case.new('a frozen one stays', nil, '3', <<~'RUBY'),
    ractor = Ractor.new { Ractor.receive }
    text = "abc".freeze
    ractor.send(text, move: true)
    puts text.size
  RUBY
  Case.new('copied, not moved', nil, '3', <<~'RUBY'),
    ractor = Ractor.new { Ractor.receive }
    text = "abc".dup
    ractor.send(text)
    puts text.size
  RUBY
  Case.new('waits for itself', 'WaitForItself', 'done', <<~'RUBY'),
    Ractor.current.join
    puts "done"
  RUBY
  Case.new('singleton method in the value', 'Uncopyable', 'true', <<~'RUBY'),
    puts Ractor.new { thing = Object.new; def thing.name = 1; thing }.value.respond_to?(:name)
  RUBY
  Case.new('standard output as the value', 'Uncopyable', 'IO', <<~'RUBY'),
    puts Ractor.new { $stdout }.value.class
  RUBY
  Case.new('method as an argument', 'Uncopyable', '1', <<~'RUBY'),
    puts Ractor.new(1.method(:to_s)) { |m| m.call }.value
  RUBY
  Case.new('method as the block', 'Uncopyable', '1', <<~'RUBY'),
    puts Ractor.new(&1.method(:to_s)).value
  RUBY
  Case.new('wait in Hash.new', 'WaitInCBlock', 'done', <<~'RUBY'),
    7.times do |fillers|
      waiting = Ractor.new { Hash.new { |_, _| Ractor.receive }[1] }
      fill = Array.new(fillers) { Ractor.new { Ractor.receive } }
      sender = Ractor.new(waiting) { |to| sleep 0.02; to << 1 }
      waiting.join
      fill.each { |ractor| ractor << 1 }
      [*fill, sender].each(&:join)
    end
    puts "done"
  RUBY
  Case.new('wait in each', nil, '3', <<~'RUBY')
    ractor = Ractor.new { [1, 2].sum { |n| Ractor.receive * n } }
    ractor << 1
    ractor << 1
    puts ractor.value
  RUBY
].freeze
