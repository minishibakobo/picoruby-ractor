class SharingTest < Picotest::Test
  def error_of
    yield
    nil
  rescue => e
    e
  end

  # ---- each of them as a constant that all Ractors use ----

  SEATS = Ractor::TVar.new(7)
  WAITING = Ractor::TVar.new(0)

  def test_two_tvars_change_together
    12.times.map do
      Ractor.new { Ractor.atomically { (SEATS.value > 0) ? SEATS.value -= 1 : WAITING.value += 1 } }
    end.each(&:join)
    assert_equal [0, 5], [SEATS.value, WAITING.value]
  end

  HIGHEST = Ractor::LockVar.new(0)

  def test_the_block_of_a_lockvar_runs_once
    runs = [3, 9, 1, 7].map do |score|
      Ractor.new(score) do |mine|
        ran = 0
        HIGHEST.update { |best| ran += 1; [best, mine].max }
        ran
      end
    end
    assert_equal [1, 1, 1, 1], runs.map(&:value)
    assert_equal 9, HIGHEST.value
  end

  SHELF = Ractor::LockHash.new(full: 6, empty: 0)

  def test_the_keys_of_a_lockhash_change_together
    movers = 6.times.map { Ractor.new { SHELF.synchronize { |shelf| shelf[:empty] += 1; shelf[:full] -= 1 } } }
    totals = 20.times.map { SHELF.to_h.values.sum }
    movers.each(&:join)
    assert_equal [6], totals.uniq
    assert_equal({ full: 0, empty: 6 }, SHELF.to_h)
  end

  LENGTHS = Ractor::KeyLockHash.new

  def test_a_keylockhash_computes_each_key_once
    words = %w[one three seven]
    counted = 3.times.map do
      Ractor.new(words) do |list|
        list.count do |word|
          new = false
          LENGTHS.update(word) { |length| length || (new = true) && word.size }
          new
        end
      end
    end
    assert_equal 3, counted.sum(&:value)
    assert_equal [3, 5, 5], words.map { |word| LENGTHS[word] }
  end

  # ---- TVar ----

  def test_tvar_alone
    tvar = Ractor::TVar.new([1])
    assert_equal [1], tvar.value
    assert_equal Ractor::TransactionError, error_of { tvar.value = 1 }.class
    assert_equal 5, Ractor::TVar.new(3).tap { |v| v.increment(2) }.value
    assert_equal "#<Ractor::TVar [1]>", tvar.inspect
  end

  def test_a_transaction_that_raises_writes_nothing
    a = Ractor::TVar.new(1)
    error_of { Ractor.atomically { a.value = 2; raise "no" } }
    assert_equal 1, a.value
    assert_equal 9, Ractor.atomically { a.value = 9; Ractor.atomically { a.value } }
  end

  def test_no_transaction_sees_half_of_another
    a = Ractor::TVar.new(100)
    b = Ractor::TVar.new(0)
    movers = 2.times.map { Ractor.new(a, b) { |x, y| 200.times { Ractor.atomically { x.value -= 1; y.value += 1 } } } }
    watcher = Ractor.new(a, b) { |x, y| 300.times.count { Ractor.atomically { x.value + y.value } != 100 } }
    assert_equal 0, watcher.value
    movers.each(&:join)
    assert_equal [-300, 400], [a.value, b.value]
  end

  # ---- LockVar ----

  def test_lockvar_loses_no_update
    var = Ractor::LockVar.new(0)
    4.times.map { Ractor.new(var) { |v| 250.times { v.increment } } }.each(&:join)
    assert_equal 1000, var.value
  end

  def test_lockvar_after_an_exception
    var = Ractor::LockVar.new(1)
    error_of { var.update { raise "no" } }
    assert_equal 1, var.value
    assert_equal 2, var.update { 2 }
  end

  def test_one_lock_at_a_time
    a = Ractor::LockVar.new(1)
    b = Ractor::LockVar.new(2)
    assert_equal Ractor::NestedLockError, error_of { a.update { b.value } }.class
    assert_equal 2, b.value
  end

  def test_what_goes_in_is_frozen
    list = ["a"]
    var = Ractor::LockVar.new(list)
    assert_true list.frozen?
    assert_true var.value[0].frozen?
    assert_equal Ractor::IsolationError, error_of { var.update { proc {} } }.class
    assert_equal ["a"], var.value
  end

  # ---- LockHash ----

  def test_lockhash
    h = Ractor::LockHash.new(a: 1)
    assert_equal [1, nil, true, false], [h[:a], h[:z], h.key?(:a), h.key?(:z)]
    assert_equal [1, :d, :z], [h.fetch(:a), h.fetch(:z, :d), h.fetch(:z) { |k| k }]
    assert_equal KeyError, error_of { h.fetch(:z) }.class
    assert_equal NoMethodError, error_of { h[:b] = 1 }.class
    h.synchronize { |x| x["b"] = 2; x.delete(:a) }
    assert_equal({ "b" => 2 }, h.to_h)
    assert_equal ["b"], h.keys
    assert_equal 2, h[h.keys[0]]
    h.synchronize { |x| x.clear }
    assert_equal({}, h.to_h)
    assert_equal ArgumentError, error_of { h[[1]] }.class
  end

  def test_keys_are_told_apart_as_eql_does
    h = Ractor::KeyLockHash.new
    port = Ractor::Port.new
    [1, 1.0, "1", :"1", nil, [1].freeze, port].each_with_index { |k, i| h[k] = i }
    assert_equal [0, 1, 2, 3, 4, 5, 6], [h[1], h[1.0], h["1"], h[:"1"], h[nil], h[[1].freeze], h[port]]
    assert_equal 6, Ractor.new(h, port) { |x, k| x[k] }.value
  end

  # ---- KeyLockHash ----

  def test_keylockhash
    h = Ractor::KeyLockHash.new
    h[:a] = 1
    assert_equal 3, h.increment(:a, 2)
    assert_equal 1, h.increment(:new)
    assert_equal 3, h.delete(:a)
    assert_nil h[:a]
    assert_equal Ractor::NestedLockError, error_of { h.update(:a) { h[:b] = 1 } }.class
    error_of { h.update(:c) { raise "no" } }
    assert_false h.key?(:c)
  end

  def test_store_if_absent_computes_once
    made = Ractor::LockVar.new(0)
    h = Ractor::KeyLockHash.new
    rs = 4.times.map { Ractor.new(h) { |x| x.store_if_absent(:k) { sleep 0.01; Ractor.current.inspect } } }
    assert_equal 1, rs.map(&:value).uniq.size
    assert_equal 0, made.value
  end

  def test_other_keys_go_on_during_an_update
    h = Ractor::KeyLockHash.new
    port = Ractor::Port.new
    r = Ractor.new(h, port) { |x, to| x.update(:slow) { to << :inside; Ractor.receive } }
    port.receive
    assert_equal 1, h.update(:other) { 1 }
    r << :done
    r.join
    assert_equal :done, h[:slow]
  end

  # ---- signals ----

  class AtOnce < Struct.new(:it)
    def initialize = super(yield)
  end

  def test_a_trap_that_raises_ends_a_wait_for_a_lock
    needs_sigint
    old = Signal.trap(:INT) { raise "trapped" }
    begin
      h = Ractor::KeyLockHash.new
      v = Ractor::LockVar.new(0)
      # Struct.new calls initialize from C, and the scheduler can not run then
      waits = [
        [h, :a, -> { h.update(:a) { 2 } }], [v, -> { v.value }],
        [h, :a, -> { AtOnce.new { h.update(:a) { 2 } } }], [v, -> { AtOnce.new { v.value } }]
      ]
      ended = waits.map do |lock, *key, wait|
        port = Ractor::Port.new
        r = Ractor.new(lock, key, port) do |l, k, to|
          l.update(*k) { to << (go = Ractor::Port.new); go.receive(timeout: 3) || :late }
        end
        go = port.receive
        kill = nil # inside of error_of, for on a slow machine the signal may come before the wait
        message = error_of { kill = IO.popen("sleep 0.1; kill -INT $PPID"); wait.call }&.message
        kill&.read
        go << :on
        [message, r.value]
      end
      assert_equal [["trapped", :on]] * 4, ended
      assert_equal [3, 4], [h.update(:a) { 3 }, v.update { 4 }]
    ensure
      Signal.trap(:INT, old || "DEFAULT")
    end
  end
end
