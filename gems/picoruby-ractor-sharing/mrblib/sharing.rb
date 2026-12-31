# The interface is that of https://github.com/ko1/ractor-sharing; what is below it is written anew for PicoRuby.

class Ractor
  # Raised inside a lock, when the block of Ractor::LockVar#update, Ractor::LockHash#synchronize or a method of
  # Ractor::KeyLockHash asks for another lock. Use Ractor::TVar to change several variables together.
  class NestedLockError < StandardError; end
  # Raised by Ractor::TVar#value= outside Ractor.atomically.
  class TransactionError < RuntimeError; end
  class RetryTransaction < Exception; end # :nodoc:

  # Which lock this Ractor is inside of. There is only ever one, so no order of locks can go wrong.
  module Holding # :nodoc: all
    class << self
      def enter(lock)
        holding = Ractor[:__ractor_holding]
        if holding
          raise NestedLockError, "already inside another #{holding.class}; use Ractor::TVar to change several of them together"
        end

        Ractor[:__ractor_holding] = lock
      end

      def leave = Ractor[:__ractor_holding] = nil
      def inside?(lock) = lock.equal?(Ractor[:__ractor_holding])
      def any? = !Ractor[:__ractor_holding].nil?
    end
  end

  # A method in C that would have to wait where Ractors share a VM (RACTOR_VMS) returns AGAIN: the others go
  # on, and it is called anew.
  module Patience # :nodoc: all
    def __patiently
      while AGAIN.equal?(found = yield)
        Task.pass
      end
      found
    end
  end

  # One variable that all Ractors see, behind a lock. What it holds is made shareable.
  #
  #   total = Ractor::LockVar.new(0)
  #   4.times.map { Ractor.new(total) { |t| t.increment } }.each(&:join)
  #   total.value   # => 4
  class LockVar
    include Patience

    # call-seq:
    #   Ractor::LockVar.new(initial = nil) -> lock_var
    #
    # Makes a variable that holds the object, which it makes shareable.
    def self.new(initial = nil) = __new(initial)

    # call-seq:
    #   lock_var.value -> object
    #
    # The value of now. Raises Ractor::NestedLockError inside a lock.
    def value
      Holding.enter(self)
      Holding.leave
      __patiently { __get }
    end

    # call-seq:
    #   lock_var.update { |value| ... } -> object
    #
    # Replaces the value with what the block returns, and answers it. The block runs once, and no other Ractor changes the
    # variable meanwhile. Raises Ractor::NestedLockError inside a lock.
    def update
      Holding.enter(self)
      begin
        __patiently { __lock }
        begin
          __set(yield(__get))
        ensure
          __unlock
        end
      ensure
        Holding.leave
      end
    end

    # call-seq:
    #   lock_var.increment(by = 1) -> number
    #
    # Adds to the value, and answers the new one.
    def increment(by = 1) = update { |value| value + by }
    # The class and what it holds.
    def inspect = "#<#{self.class} #{__peek.inspect}>"
  end

  # What a transaction has read and written so far
  class Transaction # :nodoc: all
    def self.current = Ractor[:__ractor_transaction]
    def self.current=(transaction)
      Ractor[:__ractor_transaction] = transaction
    end

    def initialize
      @began = TVar.__clock
      @values = {}
      @read = []
      @written = {}
    end

    def read(tvar)
      return @values[tvar] if @values.key?(tvar)

      found = tvar.__read(@began) or raise RetryTransaction
      @read << tvar
      @values[tvar] = found[0]
    end

    def write(tvar, value)
      @written[tvar] = true
      @values[tvar] = Ractor.make_shareable(value)
    end

    def commit
      # What it only read was as it is when it began, all of it
      return true if @written.empty?

      TVar.__commit(@began, @read, @written.keys.flat_map { |tvar| [tvar, @values[tvar]] })
    end
  end

  # A variable that all Ractors see and that changes together with others, in Ractor.atomically. What it holds is made
  # shareable.
  #
  #   from, to = Ractor::TVar.new(10), Ractor::TVar.new(0)
  #   Ractor.atomically { from.value -= 3; to.value += 3 }
  #   [from.value, to.value]   # => [7, 3]
  class TVar
    include Patience

    # call-seq:
    #   Ractor::TVar.new(initial = nil) -> tvar
    #
    # Makes a variable that holds the object, which it makes shareable.
    def self.new(initial = nil) = __new(initial)

    # call-seq:
    #   tvar.value -> object
    #
    # The value: in Ractor.atomically the one that fits all else that the block has read.
    def value
      transaction = Transaction.current
      transaction ? transaction.read(self) : __patiently { __get }
    end

    # call-seq:
    #   tvar.value = object
    #
    # Sets the value when the block of Ractor.atomically ends. Raises Ractor::TransactionError outside of one.
    def value=(value)
      transaction = Transaction.current
      raise TransactionError, "can not set without transaction" unless transaction

      transaction.write(self, value)
    end

    # call-seq:
    #   tvar.increment(by = 1) -> number
    #
    # Adds to the value, in a transaction of its own when there is none, and answers the new one.
    def increment(by = 1) = Ractor.atomically { self.value += by }
    # The class and what it holds.
    def inspect = "#<#{self.class} #{__peek.inspect}>"
  end

  # call-seq:
  #   Ractor.atomically { ... } -> object
  #
  # Runs the block, and answers what it returns. What it writes to any Ractor::TVar takes effect at once, or not at all. When
  # something that it read has changed by then, the block runs again: it must do nothing but read and write TVars. Inside
  # another one it is part of that.
  def self.atomically
    return yield if Transaction.current

    while true
      Transaction.current = transaction = Transaction.new
      begin
        result = yield
        return result if transaction.commit
      rescue RetryTransaction
        # again
      ensure
        Transaction.current = nil
      end
    end
  end

  # What Ractor::LockHash and Ractor::KeyLockHash have in common: reading.
  module SharedHash
    include Patience

    # call-seq:
    #   hash[key] -> object or nil
    #
    # The value of the key, +nil+ when there is none.
    def [](key)
      found = __patiently { __find(key) }
      found && found[0]
    end

    # call-seq:
    #   hash.fetch(key) -> object
    #   hash.fetch(key, default) -> object
    #   hash.fetch(key) { |key| ... } -> object
    #
    # The value of the key. When there is none: the default, what the block returns, or a KeyError.
    def fetch(key, *default)
      raise ArgumentError, "wrong number of arguments (given #{default.size + 1}, expected 1..2)" if default.size > 1

      found = __patiently { __find(key) }
      return found[0] if found
      return yield(key) if block_given?
      return default[0] unless default.empty?

      raise KeyError, "key not found: #{key.inspect}"
    end

    # Whether there is such a key.
    def key?(key) = !__patiently { __find(key) }.nil?
    # The keys, in an Array.
    def keys = to_h.keys

    # An ordinary Hash of all that is in it now.
    def to_h
      pairs = __patiently { __pairs }
      hash = {}
      i = 0
      while i < pairs.size
        hash[pairs[i]] = pairs[i + 1]
        i += 2
      end
      hash
    end

    # The class and what it holds.
    def inspect = "#<#{self.class} #{to_h.inspect}>"
  end

  # A Hash that all Ractors see, behind one lock. It is written inside #synchronize. Keys and values are made shareable.
  #
  #   stock = Ractor::LockHash.new({ apple: 3 })
  #   Ractor.new(stock) { |s| s.synchronize { s[:apple] -= 1 } }.join
  #   stock[:apple]   # => 2
  class LockHash
    include SharedHash

    # call-seq:
    #   Ractor::LockHash.new(initial = nil) -> lock_hash
    #
    # Makes one with the pairs of an ordinary Hash, or an empty one.
    def self.new(initial = nil)
      hash = __new
      initial&.each { |key, value| hash.__patiently { hash.__store(key, value) } }
      hash
    end

    # call-seq:
    #   lock_hash.synchronize { |lock_hash| ... } -> object
    #
    # Runs the block, which may write, and answers what it returns. No other Ractor writes meanwhile or sees half of it. Raises
    # Ractor::NestedLockError inside another lock.
    def synchronize
      return yield(self) if Holding.inside?(self)

      Holding.enter(self)
      begin
        __patiently { __lock }
        begin
          yield self
        ensure
          __unlock
        end
      ensure
        Holding.leave
      end
    end

    # call-seq:
    #   lock_hash[key] = value -> value
    #
    # Raises NoMethodError outside #synchronize.
    def []=(key, value)
      only_inside(:[]=)
      __patiently { __store(key, value) }
    end

    # call-seq:
    #   lock_hash.delete(key) -> object or nil
    #
    # Takes the key out, and answers its value. Raises NoMethodError outside #synchronize.
    def delete(key)
      only_inside(:delete)
      __patiently { __delete(key) }
    end

    # call-seq:
    #   lock_hash.clear -> self
    #
    # Takes all out. Raises NoMethodError outside #synchronize.
    def clear
      only_inside(:clear)
      keys.each { |key| delete(key) }
      self
    end

    private def only_inside(name)
      return if Holding.inside?(self)

      raise NoMethodError, "'#{name}' is only allowed inside Ractor::LockHash#synchronize"
    end
  end

  # A Hash that all Ractors see, with a lock for each key: those that change different keys do not wait for each other. Keys and
  # values are made shareable.
  #
  #   seen = Ractor::KeyLockHash.new
  #   %w[a b a].map { |word| Ractor.new(seen, word) { |s, w| s.increment(w) } }.each(&:join)
  #   seen["a"]   # => 2
  class KeyLockHash
    include SharedHash

    # call-seq:
    #   Ractor::KeyLockHash.new(initial = nil) -> hash
    #
    # Makes one with the pairs of an ordinary Hash, or an empty one.
    def self.new(initial = nil)
      hash = __new
      initial&.each { |key, value| hash.__patiently { hash.__store(key, value) } }
      hash
    end

    # call-seq:
    #   hash.update(key) { |value| ... } -> object
    #
    # Replaces the value of the key with what the block returns, and answers it. The block gets +nil+ when there is no such key.
    # Nobody else changes the key meanwhile. Raises Ractor::NestedLockError inside a lock.
    def update(key)
      claim(key) do
        value = yield(self[key])
        __patiently { __store(key, value) }
        value
      end
    end

    # call-seq:
    #   hash[key] = value -> value
    #
    # Waits for an update of the same key.
    def []=(key, value)
      claim(key) { __patiently { __store(key, value) } }
    end

    # call-seq:
    #   hash.delete(key) -> object or nil
    #
    # Takes the key out, and answers its value.
    def delete(key)
      claim(key) { __patiently { __delete(key) } }
    end

    # call-seq:
    #   hash.increment(key, by = 1) -> number
    #
    # Adds to the value of the key, which counts as 0 when there is none, and answers the new one.
    def increment(key, by = 1) = update(key) { |value| (value || 0) + by }

    # call-seq:
    #   hash.store_if_absent(key) { |key| ... } -> object or nil
    #
    # The value of the key. When there is none, the block computes it: once, however many Ractors ask.
    def store_if_absent(key)
      value = self[key]
      return value unless value.nil?

      claim(key) do
        value = self[key]
        if value.nil?
          value = yield(key)
          __patiently { __store(key, value) } unless value.nil?
        end
        value
      end
    end

    private def claim(key)
      Holding.enter(self)
      begin
        __patiently { __claim(key) }
        begin
          yield
        ensure
          __unclaim(key)
        end
      ensure
        Holding.leave
      end
    end
  end
end
