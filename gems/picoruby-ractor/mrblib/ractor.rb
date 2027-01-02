# A Ractor runs a block beside the rest of the program, on another core where there is one, and shares no object with it.
# What goes in and out is a message: the arguments of Ractor.new, what #send and Ractor::Port#send carry, and the #value.
#
#   ractors = [20, 21, 22].map { |n| Ractor.new(n) { |x| (1..x).sum } }
#   ractors.map(&:value)   # => [210, 231, 253]
#
# === What goes as a message
#
# A message is a copy, or with <tt>move: true</tt> the object itself: the sender can not use it any more. Numbers, Strings,
# Symbols, Arrays, Hashes, Structs, Ranges, Times, exceptions and objects of the program's own classes can go. A Proc can
# when Ractor.shareable_proc made it; an IO only by a move, with picoruby-ractor-socket. Anything else raises
# Ractor::Error where it is sent.
#
# A frozen object is shareable, as in CRuby, but arrives as an equal copy: <tt>equal?</tt> says no. Only a Ractor, a
# Ractor::Port and the variables of picoruby-ractor-sharing are the same object everywhere.
#
# === What a Ractor may use
#
# The block sees outer variables only when they hold something shareable and are never written again. Global variables,
# constants that hold something unshareable, and changes to the program's classes are the main Ractor's. A gem written in C
# works in a Ractor when the build says that it may: see Ractor.supports?.
#
# === Exceptions
#
# Ractor::IsolationError:: the code reaches for something that belongs to another Ractor
# Ractor::MovedError::     an object is used after it was moved away
# Ractor::RemoteError::    an exception ended the other Ractor: +cause+ has it
# Ractor::ClosedError::    the port is closed
# Ractor::Error::          the other cases, and the superclass of all but ClosedError, which is a StopIteration
class Ractor
  # :stopdoc:

  # A wait returns this when another task of the VM should run first.
  private_constant :AGAIN if respond_to?(:private_constant)

  # :startdoc:

  # call-seq:
  #   Ractor.new(*args, name: nil) { |*args| ... } -> ractor
  #
  # Starts a Ractor that runs the block, and answers it at once. The arguments go to the block as messages, so as copies.
  # +self+ in the block is the new Ractor.
  #
  #   r = Ractor.new("a", "b", name: "joiner") { |x, y| x + y }
  #   r.name    # => "joiner"
  #   r.value   # => "ab"
  #
  # Raises Ractor::IsolationError here, and not later, when the block uses an outer variable that holds something unshareable
  # or is written again; Ractor::Error when an argument can not be sent; ArgumentError without a block; TypeError when the name
  # is not a String.
  #
  # Unlike CRuby, the block takes a class as it is when the Ractor first uses it: what the main Ractor changes in it later does
  # not arrive.
  def self.new(*args, name: nil, &block)
    raise ArgumentError, "must be called with a block" unless block
    raise TypeError, "no implicit conversion of #{name.class} into String" unless name.nil? || name.is_a?(String)

    __start(name, args, block)
  end

  # call-seq:
  #   Ractor.receive(timeout: nil) -> object or nil
  #
  # Takes the next message that was sent to the current Ractor, and waits for one when there is none. After +timeout+ seconds
  # it answers +nil+. The same as <tt>Ractor.current.default_port.receive</tt>.
  #
  #   r = Ractor.new { Ractor.receive * 2 }
  #   r << 21
  #   r.value   # => 42
  def self.receive(timeout: nil)
    current.default_port.receive(timeout: timeout)
  end

  # call-seq:
  #   Ractor.recv(timeout: nil) -> object or nil
  #
  # The same as Ractor.receive.
  def self.recv(timeout: nil)
    current.default_port.receive(timeout: timeout)
  end

  # call-seq:
  #   Ractor.select(*ports_or_ractors, timeout: nil) -> [port, message], [ractor, value] or nil
  #
  # Waits for the first of several: a message on one of the ports, which have to be the current Ractor's own, or the end of one
  # of the Ractors. Answers which it was, and the message or the value; +nil+ after +timeout+ seconds.
  #
  #   a, b = Ractor::Port.new, Ractor::Port.new
  #   Ractor.new(b) { |port| port << :hello }
  #   Ractor.select(a, b) == [b, :hello]   # => true
  #
  # Raises Ractor::RemoteError when an exception ended the Ractor, Ractor::ClosedError when a port is closed and empty,
  # Ractor::Error for a port of another Ractor, and ArgumentError when there is nothing to wait for.
  def self.select(*ports, timeout: nil)
    raise ArgumentError, "specify at least one Ractor::Port or Ractor" if ports.empty?

    ractors = ports.select { |port| port.is_a?(Ractor) }
    others = ports - ractors
    raise ArgumentError, "should be Ractor::Port or Ractor" unless others.all? { |port| port.is_a?(Ractor::Port) }

    monitor = nil
    begin
      unless ractors.empty?
        monitor = Ractor::Port.new
        others.unshift(monitor)
        ractors.each { |ractor| ractor.monitor(monitor) }
      end
      deadline = __deadline(timeout)
      while AGAIN.equal?(found = __select(others, deadline))
        Task.pass
      end
      return found unless found && found[0].equal?(monitor)

      ractor = found[1][0]
      [ractor, ractor.value]
    ensure
      if monitor
        ractors.each { |ractor| ractor.unmonitor(monitor) }
        monitor.close
      end
    end
  end

  # call-seq:
  #   Ractor.make_shareable(obj, copy: false) -> obj
  #
  # Freezes the object and all it refers to, and answers it. With <tt>copy: true</tt> it leaves the object alone and freezes a
  # copy.
  #
  #   TABLE = Ractor.make_shareable({ apple: ["red", 120] })
  #   Ractor.new { TABLE[:apple] }.value   # => ["red", 120]
  #
  # Raises Ractor::Error when something in it can not be shareable, as an IO.
  #
  # Unlike CRuby, a shareable Hash, Array or object is still copied each time that it goes to another Ractor. The bytes of a
  # frozen String of 1 KB or more are not: all Ractors read them in one place. Ractor::Table does that for Hashes and Arrays.
  def self.make_shareable(obj, copy: false)
    __freeze(copy ? __copy(obj) : obj)
  end

  # call-seq:
  #   Ractor.pause { ... } -> object
  #
  # Runs the block while the other Ractors stand still, and answers what it answers. On a board whose program is in the flash
  # (the RP2350), a Ractor can not run while the main one writes a file there or reads the BOOTSEL button:
  #
  #   Ractor.pause { File.open("/home/log.txt", "a") { |f| f.puts line } }
  #
  # Without this the board stops, or goes on with wrong code. Nothing tells before it happens. Where there is no Ractor yet,
  # and after the last one has ended, it is still needed once any has run.
  #
  # To wait for another Ractor in the block raises Ractor::Error, as it can not answer. To send is fine. Only the main Ractor
  # can do this. On other platforms the others go on, and the rest is the same. CRuby has no such method.
  def self.pause
    __pause(true)
    begin
      yield
    ensure
      __pause(false)
    end
  end

  # The keyword is `self:`, which a method body can not name as a variable.
  # call-seq:
  #   Ractor.shareable_proc(self: nil) { |*args| ... } -> proc
  #
  # Makes a Proc that can go to other Ractors and be called there. +self+ in it is +nil+, or the shareable object given.
  #
  #   add = Ractor.shareable_proc { |a, b| a + b }
  #   Ractor.new(add) { |f| f.call(1, 2) }.value   # => 3
  #
  # Raises Ractor::IsolationError when the block uses an outer variable that holds something unshareable, or when the object
  # given for +self+ is unshareable.
  def self.shareable_proc(**options, &block)
    __isolate(block, __receiver(options, block), false)
  end

  # call-seq:
  #   Ractor.shareable_lambda(self: nil) { |*args| ... } -> lambda
  #
  # As Ractor.shareable_proc, but it makes a lambda.
  def self.shareable_lambda(**options, &block)
    __isolate(block, __receiver(options, block), true)
  end

  def self.__receiver(options, block) # :nodoc:
    raise ArgumentError, "tried to create Proc object without a block" unless block

    receiver = options.delete(:self)
    raise ArgumentError, "unknown keyword: #{options.keys[0].inspect}" unless options.empty?
    raise IsolationError, "self should be shareable: #{receiver}" unless shareable?(receiver)

    receiver
  end

  # call-seq:
  #   Ractor[key] -> object or nil
  #
  # What the current Ractor keeps under the key, a Symbol or a String. Each Ractor has its own; the object may be unshareable.
  #
  #   Ractor[:log] = []
  #   Ractor.new { Ractor[:log] }.value   # => nil
  def self.[](key)
    __storage[__key(key)]
  end

  # call-seq:
  #   Ractor[key] = value -> value
  #
  # Keeps an object for the current Ractor alone. See Ractor.[].
  def self.[]=(key, value)
    __storage[__key(key)] = value
  end

  # call-seq:
  #   Ractor.store_if_absent(key) { |nil| ... } -> object
  #
  # What the current Ractor keeps under the key. When that is nothing yet, the value of the block is kept and answered.
  #
  #   Ractor.store_if_absent(:cache) { {} }[:a] = 1
  #   Ractor[:cache]   # => {a: 1}
  def self.store_if_absent(key)
    key = __key(key)
    __storage[key] = yield(nil) unless __storage.key?(key)
    __storage[key]
  end

  def self.__key(key) # :nodoc:
    raise TypeError, "#{key.inspect} is not a symbol nor a string" unless key.is_a?(Symbol) || key.is_a?(String)

    key.to_sym
  end

  def self.__deadline(timeout) # :nodoc:
    return nil if timeout.nil?
    raise TypeError, "can't convert #{timeout.class} into time interval" unless timeout.is_a?(Numeric)
    raise ArgumentError, "time interval must not be negative" if timeout < 0

    __after(timeout)
  end

  # call-seq:
  #   ractor.send(obj, move: false) -> self
  #
  # Sends a message to the Ractor's default port, where its Ractor.receive takes it. It does not wait. See Ractor::Port#send.
  def send(obj, move: false)
    default_port.__send(obj, move)
    self
  end

  # call-seq:
  #   ractor << obj -> self
  #
  # The same as <tt>ractor.send(obj)</tt>.
  def <<(obj)
    default_port.__send(obj)
    self
  end

  # call-seq:
  #   ractor.join -> self
  #
  # Waits until the Ractor has ended. Raises Ractor::RemoteError when an exception ended it: +cause+ is that exception.
  #
  #   r = Ractor.new { raise ArgumentError, "no" }
  #   begin
  #     r.join
  #   rescue Ractor::RemoteError => e
  #     e.cause          # => #<ArgumentError: no>
  #     e.ractor == r    # => true
  #   end
  def join
    while AGAIN.equal?(ok = __join)
      Task.pass
    end
    __value unless ok # raises what ended it
    self
  end

  # call-seq:
  #   ractor.value -> object
  #
  # Waits until the Ractor has ended, as #join does, and answers what its block returned. It can be taken once.
  #
  #   Ractor.new { 1 + 2 }.value   # => 3
  #
  # Raises Ractor::RemoteError as #join does, and Ractor::Error when the value was taken already, or can not be sent.
  #
  # Unlike CRuby, the value is a copy: an IO, a Proc that is not shareable and singleton methods do not come over.
  def value
    join
    __value
  end

  # call-seq:
  #   ractor.close -> port
  #
  # Closes the default port. Only the Ractor itself can. See Ractor::Port#close.
  def close
    default_port.close
  end

  # call-seq:
  #   ractor[key] -> object or nil
  #
  # As Ractor.[], which is the one to use. Raises RuntimeError unless the receiver is the current Ractor.
  def [](key)
    raise "Cannot get ractor local storage for non-current ractor" unless equal?(Ractor.current)

    Ractor[key]
  end

  # call-seq:
  #   ractor[key] = value -> value
  #
  # As Ractor.[]=, which is the one to use. Raises RuntimeError unless the receiver is the current Ractor.
  def []=(key, value)
    raise "Cannot set ractor local storage for non-current ractor" unless equal?(Ractor.current)

    Ractor[key] = value
  end

  private def receive(timeout: nil)
    default_port.receive(timeout: timeout)
  end

  private def recv(timeout: nil)
    default_port.receive(timeout: timeout)
  end

  # :stopdoc:

  # The task that a Ractor is, where several share a VM (RACTOR_VMS)
  def self.__guest
    Proc.new do # `proc` is of mruby-proc-ext, which a board may not have
      begin
        block, args = __arrive
        __leave(current.instance_exec(*args, &block), true)
      rescue Exception => e
        __leave(e, false)
      end
    end
  end

  # :startdoc:

  ##
  # :singleton-method: current
  # :call-seq:
  #   Ractor.current -> ractor
  #
  # The Ractor that runs this.

  ##
  # :singleton-method: main
  # :call-seq:
  #   Ractor.main -> ractor
  #
  # The Ractor that the program began in.

  ##
  # :singleton-method: main?
  # :call-seq:
  #   Ractor.main? -> true or false
  #
  # Whether the current Ractor is the main one.

  ##
  # :singleton-method: count
  # :call-seq:
  #   Ractor.count -> integer
  #
  # How many Ractors have not ended, the main one included.

  ##
  # :singleton-method: shareable?
  # :call-seq:
  #   Ractor.shareable?(obj) -> true or false
  #
  # Whether the object and all it refers to are frozen, or of a kind that can be shared: a class, a Ractor, a Ractor::Port,
  # a Proc of Ractor.shareable_proc.
  #
  #   Ractor.shareable?([1, 2].freeze)      # => true
  #   Ractor.shareable?(["a".dup].freeze)   # => false

  ##
  # :singleton-method: supports?
  # :call-seq:
  #   Ractor.supports?(feature) -> true or false
  #
  # Whether a Ractor of this build, other than the main one, can use a gem or a feature. A gem goes by its name without
  # <tt>picoruby-</tt> or <tt>mruby-</tt>. There are also <tt>:thread</tt>, <tt>:file</tt>, <tt>:parallel</tt> (Ractors
  # run at the same time), <tt>:table</tt> (Ractor::Table),
  # <tt>:frozen_sharing</tt> and <tt>:checked_moves</tt>. A name that is not known is +false+.
  #
  #   Ractor.new { Ractor.supports?(:socket) ? TCPSocket.new("127.0.0.1", 80) : nil }
  #
  # CRuby has no such method: cruby/ractor_supports.rb adds it there.

  ##
  # :method: name
  # :call-seq:
  #   ractor.name -> string or nil
  #
  # The name given to Ractor.new.

  ##
  # :method: default_port
  # :call-seq:
  #   ractor.default_port -> port
  #
  # The port that #send writes to and Ractor.receive reads from.

  ##
  # :method: alive?
  # :call-seq:
  #   ractor.alive? -> true or false
  #
  # Whether the Ractor has not ended.

  ##
  # :method: monitor
  # :call-seq:
  #   ractor.monitor(port) -> true or false
  #
  # Has the port told when the Ractor ends: it gets <tt>[ractor, :exited]</tt>, or <tt>[ractor, :aborted]</tt> when an
  # exception ended it. Answers +false+ when the Ractor has ended already; the port is told all the same.

  ##
  # :method: unmonitor
  # :call-seq:
  #   ractor.unmonitor(port) -> self
  #
  # Takes back what #monitor asked for.

  ##
  # :method: inspect
  # :call-seq:
  #   ractor.inspect -> string
  #
  # The number, the name, the place of the block and the state of the Ractor. Also as +to_s+.

  # Raised by Ractor#join, Ractor#value and Ractor.select when an exception ended the other Ractor. +cause+ is a copy of
  # that exception.
  class RemoteError
    # The Ractor that ended.
    attr_reader :ractor
  end

  # Where messages arrive. Any Ractor can send to a port; only the one that made it can receive from it and close it. A port
  # is the same object everywhere, so it can itself go as a message, as the place to answer to.
  #
  #   port = Ractor::Port.new
  #   Ractor.new(port) { |to| to << 42 }
  #   port.receive   # => 42
  class Port
    # call-seq:
    #   port.send(obj, move: false) -> self
    #
    # Sends a copy of the object. It does not wait: the messages queue up. With <tt>move: true</tt> the object goes itself and
    # this Ractor loses it. A long String then goes without a copy of its bytes.
    #
    #   port = Ractor::Port.new
    #   text = "abc".dup
    #   port.send(text, move: true)
    #   text.size   # raises Ractor::MovedError
    #
    # Raises Ractor::ClosedError when the port is closed or its Ractor has ended, and Ractor::Error when the object can not be
    # sent; then nothing has moved.
    #
    # What was moved raises Ractor::MovedError when a method is called on it, and TypeError when it is handed to a method written
    # in C. On a build with <tt>g.ractor moved: :fast</tt> a reference to it in an Array, a Hash, an instance variable or a
    # kept block may count as an empty object there instead: see <tt>Ractor.supports?(:checked_moves)</tt>.
    def send(obj, move: false)
      __send(obj, move)
    end

    # call-seq:
    #   port << obj -> self
    #
    # The same as <tt>port.send(obj)</tt>.
    def <<(obj)
      __send(obj)
    end

    # call-seq:
    #   port.receive(timeout: nil) -> object or nil
    #
    # Takes the next message, and waits for one when there is none. After +timeout+ seconds it answers +nil+.
    #
    # Raises Ractor::ClosedError when the port is closed and empty, and Ractor::Error in any Ractor but the one that made the
    # port.
    def receive(timeout: nil)
      deadline = timeout && Ractor.__deadline(timeout)
      while AGAIN.equal?(obj = __receive(deadline))
        Task.pass
      end
      obj
    end

    ##
    # :singleton-method: new
    # :call-seq:
    #   Ractor::Port.new -> port
    #
    # Makes a port of the current Ractor.

    ##
    # :method: close
    # :call-seq:
    #   port.close -> self
    #
    # Closes the port: nothing more can be sent to it, and what has arrived can still be received. Raises Ractor::Error in
    # any Ractor but the one that made it. The ports of a Ractor close when it ends.

    ##
    # :method: closed?
    # :call-seq:
    #   port.closed? -> true or false
    #
    # Whether the port is closed.

    ##
    # :method: inspect
    # :call-seq:
    #   port.inspect -> string
    #
    # The number of the port and that of its Ractor. Also as +to_s+.
  end

  # A Hash or an Array that all Ractors read in one place. To send it costs the same however big it is, and many Ractors that
  # hold it take the memory once.
  #
  #   PRICES = Ractor::Table.new({ "apple" => { "yen" => 120, "tags" => ["red"] } })
  #   Ractor.new(PRICES) { |t| t["apple"]["yen"] }.value   # => 120
  #
  # Ractor::Table.new reads the object once and leaves it as it is; the table never changes. In it can be Hashes, Arrays,
  # Strings, Symbols, Integers, Floats, +true+, +false+ and +nil+, and as keys all of these but Hashes and Arrays. Anything
  # else raises Ractor::Error.
  #
  # It is not a Hash: what is asked for becomes an object then, and a Hash or Array inside is a Ractor::Table again. #to_h and
  # #to_a make ordinary ones of it, for a method that wants one.
  #
  # CRuby has no such class. There a Hash from Ractor.make_shareable does the same.
  class Table
    include Enumerable

    ##
    # :singleton-method: new
    # :call-seq:
    #   Ractor::Table.new(hash_or_array) -> table
    #
    # Makes a table of what the Hash or the Array has now. Raises Ractor::Error for an object that can not be in a table.

    ##
    # :method: []
    # :call-seq:
    #   table[key_or_index] -> object or nil
    #
    # What is under the key, or in an Array at the index, which counts from the end when it is negative. +nil+ when there is
    # nothing.

    ##
    # :method: key?
    # :call-seq:
    #   table.key?(key) -> true or false
    #
    # Whether the key, or in an Array the index, is there.

    ##
    # :method: size
    # :call-seq:
    #   table.size -> integer
    #
    # The number of pairs or of elements. Also as +length+.

    ##
    # :method: hash?
    # :call-seq:
    #   table.hash? -> true or false
    #
    # Whether it was made from a Hash, not an Array.

    alias length size

    # call-seq:
    #   table.fetch(key) -> object
    #   table.fetch(key, default) -> object
    #   table.fetch(key) { |key| ... } -> object
    #
    # As #[], but for a key that is not there it gives the default or what the block returns, and without them raises KeyError,
    # or IndexError in an Array.
    def fetch(key, *default)
      return self[key] if key?(key)
      return yield(key) if block_given?
      return default[0] unless default.empty?

      raise hash? ? KeyError : IndexError, "#{hash? ? "key" : "index"} not found: #{key.inspect}"
    end

    # call-seq:
    #   table.dig(key, ...) -> object or nil
    #
    # Goes down one key after the other, and is +nil+ as soon as one is not there.
    def dig(key, *rest)
      found = self[key]
      found.nil? || rest.empty? ? found : found.dig(*rest)
    end

    # call-seq:
    #   table.each { |key, value| ... } -> table
    #   table.each { |element| ... } -> table
    #
    # Runs the block for each pair or element, in the order of the Hash or Array it was made from. Without a block, an
    # Enumerator.
    def each
      return to_enum(:each) unless block_given?

      i = 0
      n = size
      if hash?
        while i < n
          yield [__key_at(i), __value_at(i)]
          i += 1
        end
      else
        while i < n
          yield self[i]
          i += 1
        end
      end
      self
    end

    # call-seq:
    #   table.keys -> array
    #
    # The keys, or the indexes of an Array.
    def keys = (0...size).map { |i| __key_at(i) }

    # call-seq:
    #   table.values -> array
    #
    # The values, or the elements of an Array. A Hash or an Array among them is a Ractor::Table.
    def values = hash? ? (0...size).map { |i| __value_at(i) } : to_enum(:each).to_a

    # call-seq:
    #   table.empty? -> true or false
    #
    # Whether there is nothing in it.
    def empty? = size == 0

    # call-seq:
    #   table.to_h -> hash
    #
    # A Hash with ordinary objects all the way down, which the program can change.
    def to_h = hash? ? __copy : super

    # call-seq:
    #   table.to_a -> array
    #
    # An Array with ordinary objects all the way down. Of a Hash, its pairs.
    def to_a = hash? ? __copy.to_a : __copy

    # call-seq:
    #   table.inspect -> string
    #
    # All of it as text, which for a big table is long. Also as +to_s+.
    def inspect = "#<Ractor::Table #{__copy.inspect}>"

    # The same as #inspect.
    alias to_s inspect
  end

  # What is left of an object that was moved to another Ractor: every method raises Ractor::MovedError.
  class MovedObject < BasicObject
    # :stopdoc:
    def method_missing(name, *)
      ::Kernel.raise ::Ractor::MovedError, "can not send any methods to a moved object"
    end

    def ==(_other) = method_missing(:==)
    def !() = method_missing(:!)
    def !=(_other) = method_missing(:!=)
    def __send__(*) = method_missing(:__send__)
    def __id__ = method_missing(:__id__)
    def instance_eval(*) = method_missing(:instance_eval)
    def instance_exec(*) = method_missing(:instance_exec)
  end
end
