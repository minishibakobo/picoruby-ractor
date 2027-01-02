class RactorTest < Picotest::Test
  LIMIT = 10
  UNSHAREABLE = [1]

  class Point
    attr_reader :x
    def initialize(x) = @x = x
    def grow = @x += LIMIT
    def boom = UNSHAREABLE
    def self.origin = new(0)
  end

  class Boom < StandardError
    attr_reader :code
    def initialize(message, code)
      super(message)
      @code = code
    end
  end

  class Settings
    @level = 1
    @list = [1]
    @reader = [2]
    @@limit = 2
    @@names = ["a"]
    class << self
      attr_reader :reader
      def level = @level
      def list = @list
      def limit = @@limit
      def names = @@names
    end
  end

  module Kit
    FOUR = 4
  end

  Pair = Data.define(:left, :right) do
    def sum = left + right
  end

  def error_of
    yield
    nil
  rescue => e
    e
  end

  def test_value_and_arguments
    assert_equal 3, Ractor.new(1, 2) { |a, b| a + b }.value
    assert_equal [], Ractor.new { |*rest| rest }.value
  end

  # Where Ractors share a VM, one that is asked something does not line up behind those that compute.
  def test_an_answer_does_not_wait_for_those_that_compute
    echo = Ractor.new { while (port = Ractor.receive); port << 1; end }
    port = Ractor::Port.new
    busy = 4.times.map { Ractor.new(port) { |ready| ready << 1; t = Ractor.receive; n = 0; n += 1 while Time.now.to_f < t; n } }
    4.times { port.receive }
    ending = Time.now.to_f + 1
    busy.each { |r| r << ending }
    15.times { echo << port; port.receive }
    assert_equal true, Time.now.to_f < ending
    echo << nil
    assert_equal true, busy.map(&:value).all? { |n| n > 0 }
  end

  def test_receive
    r = Ractor.new { [Ractor.receive, Ractor.receive] }
    r.send(1) << 2
    assert_equal [1, 2], r.value
  end

  def test_self_and_names
    r = Ractor.new(name: "worker") { [equal?(Ractor.current), name, Ractor.main?, Ractor.main == self] }
    assert_equal [true, "worker", false, false], r.value
    assert_equal "worker", r.name
    assert_true Ractor.main?
    assert_true Ractor.current.equal?(Ractor.main)
    assert_true Ractor.new { Ractor.receive }.tap { |x| x << 1 }.inspect.start_with?("#<Ractor:#")
  end

  def test_count_and_alive
    100.times { sleep 0.01 if Ractor.count > 1 } # those of the other tests come to their end
    before = Ractor.count
    r = Ractor.new { Ractor.receive }
    assert_equal before + 1, Ractor.count
    assert_true r.alive?
    r << 1
    r.join
    assert_false r.alive?
    assert_equal before, Ractor.count
  end

  def test_values_cross_as_they_are
    value = [nil, true, false, 1, -(2**29), 1.5, :sym, "text", "日本語", "\xff\x00", 1..3, ("a".."c"), { a: 1, "b" => [2] },
             :"a symbol only here"]
    assert_equal value, Ractor.new(value) { |v| v }.value
    assert_equal "日本語".size, Ractor.new("日本語") { |v| v.size }.value
  end

  def test_an_argument_is_a_copy
    text = "abc"
    assert_equal "abcd", Ractor.new(text) { |t| t << "d" }.value
    assert_equal "abc", text
  end

  def test_an_object_met_twice_stays_one
    shared = "s"
    loop_ary = [shared, shared]
    loop_ary << loop_ary
    assert_equal [true, true, 3], Ractor.new(loop_ary) { |a| [a[0].equal?(a[1]), a[2].equal?(a), a.size] }.value
  end

  def test_frozen_stays_frozen
    assert_equal [true, false, true], Ractor.new(["a".freeze, "b"].freeze) { |a| [a.frozen?, a[1].frozen?, a[0].frozen?] }.value
  end

  def test_hash_default
    h = Hash.new(5)
    assert_equal 5, Ractor.new(h) { |x| x[:none] }.value
    assert_equal "can not copy Hash object.", error_of { Ractor.new(Hash.new { 1 }) {} }.message
  end

  def test_a_time_goes_over
    at = Time.at(1_800_000_000, 250_000)
    assert_equal [at, 250_000], Ractor.new(at) { |t| [t, t.usec] }.value
  end

  def test_variables_of_a_string_an_array_and_a_hash
    list = ["a", [1], { b: 2 }].map { |v| v.dup.tap { |o| o.instance_variable_set(:@note, [v.class.to_s]) } }
    assert_equal [["String"], ["Array"], ["Hash"]], Ractor.new(list) { |l| l.map { |o| o.instance_variable_get(:@note) } }.value
  end

  def test_the_main_ractor_stays_open_to_new_classes
    Ractor.new { Point.new(1) }.value
    assert_equal :ok, Object.const_set(:MadeAfterwards, :ok)
  end

  def test_a_module_goes_over
    assert_equal 4, Ractor.new { Kit.const_get(:FOUR) }.value
  end

  def test_classes_go_over
    assert_equal [10, 0, 10], Ractor.new(Point.new(0)) { |p| [p.grow, Point.origin.x, LIMIT] }.value
    assert_equal 7, Ractor.new { Point.new(7) }.value.x
    assert_equal [3, 4], Ractor.new(Pair.new(1, 2)) { |p| [p.sum, p.with(left: 2).sum] }.value
  end

  def test_an_unshareable_constant
    e = error_of { Ractor.new { Point.new(1).boom }.value }
    assert_equal Ractor::RemoteError, e.class
    assert_equal Ractor::IsolationError, e.cause.class
    assert_equal "can not access non-shareable objects in constant RactorTest::UNSHAREABLE of a class/module created by another Ractor.", e.cause.message
  end

  def test_isolation
    unshareable = [1]
    assert_equal Ractor::IsolationError, error_of { Ractor.new { unshareable } }.class
    number = 5
    assert_equal 6, Ractor.new { number + 1 }.value
    assert_equal 7, Ractor.new { [1].map { |x| x + number + 1 }[0] }.value
  end

  def test_an_outer_variable_that_changes
    number = 5
    e = error_of { Ractor.new { number = 6 } }
    assert_equal "can not make a Proc shareable because it accesses outer variables (number).", e.message
    e = error_of { Ractor.new { number } }
    assert_equal "cannot make a shareable Proc because the outer variable 'number' may be reassigned.", e.message
    assert_equal [2, 4], [1, 2].map { |i| twice = i * 2; Ractor.new { twice } }.map(&:value)
    assert_equal [[5, 6], [1, 2]], [defaults, defaults(1, k: 2)]
  end

  def defaults(a = 5, k: 6) = Ractor.new { [a, k] }.value

  def test_a_global_variable_raises_where_it_is_used
    assert_equal [:before, "can not access global variable $some_global from non-main Ractor"], Ractor.new {
      seen = [:before]
      begin
        $some_global
      rescue Ractor::IsolationError => e
        seen << e.message
      end
      seen
    }.value
    assert_equal Ractor::IsolationError, error_of { Ractor.new { $some_global = 1 }.value }.cause.class
  end

  def test_variables_of_a_class
    assert_equal [1, 2], Ractor.new { [Settings.level, Settings.limit] }.value
    e = error_of { Ractor.new { Settings.list }.value }.cause
    assert_equal "can not get unshareable values from instance variables of classes/modules created by another Ractor " \
                 "(@list from RactorTest::Settings)", e.message
    assert_equal e.message, error_of { Ractor.new { Settings.reader }.value }.cause.message.sub("@reader", "@list")
    e = error_of { Ractor.new { Settings.names }.value }.cause
    assert_equal "can not read non-shareable class variable @@names of RactorTest::Settings, which was created by another Ractor", e.message
  end

  def test_a_class_without_a_name
    assert_equal 3, Ractor.new(Struct.new(:a).new(3)) { |s| s.a }.value
    c = Class.new { def hi = :hi }
    assert_true Ractor.new(c) { |k| k }.value.equal?(c)
    assert_equal [:hi, true], Ractor.new(c.new, c) { |o, k| [o.hi, o.is_a?(k)] }.value
    assert_equal :there, Ractor.new { Class.new { def hi = :there }.new }.value.hi
  end

  def test_an_exception_comes_back
    r = Ractor.new { raise Boom.new("no", 42) }
    e = error_of { r.value }
    assert_equal Ractor::RemoteError, e.class
    assert_true e.ractor.equal?(r)
    assert_equal [Boom, "no", 42], [e.cause.class, e.cause.message, e.cause.code]
    assert_equal "The value was already taken", error_of { r.join }.message
  end

  def test_value_that_can_not_leave
    assert_equal "can not copy Proc object.", error_of { Ractor.new { proc {} }.value }.message
    r = Ractor.new { proc {} }
    assert_true r.join.equal?(r)
  end

  def test_ports
    port = Ractor::Port.new
    3.times { |i| Ractor.new(port, i) { |to, n| to << n * n } }
    assert_equal [0, 1, 4], [port.receive, port.receive, port.receive].sort
    assert_false port.closed?
    port.close
    assert_true port.closed?
    assert_equal Ractor::ClosedError, error_of { port << 1 }.class
    assert_equal Ractor::ClosedError, error_of { port.receive }.class
  end

  def test_a_closed_port_gives_what_it_has
    port = Ractor::Port.new
    port << 1 << 2
    assert_true port.close.equal?(port)
    got = []
    loop { got << port.receive }
    assert_equal [1, 2], got
  end

  def test_only_its_creator_receives_from_a_port
    e = error_of { Ractor.new(Ractor::Port.new) { |port| port.receive }.value }
    assert_equal "only allowed from the creator Ractor of this port", e.cause.message
  end

  def test_an_ended_ractor_takes_nothing
    r = Ractor.new {}
    r.join
    assert_equal Ractor::ClosedError, error_of { r << 1 }.class
  end

  def test_a_port_is_the_same_object
    port = Ractor::Port.new
    back = Ractor.new(port) { |x| [x, x.equal?(x)] }.value[0]
    assert_true back.equal?(port)
    assert_equal :here, { port => :here }[back]
  end

  def test_timeouts
    started = Time.now
    assert_nil Ractor.receive(timeout: 0.02)
    assert_true Time.now - started >= 0.02
    assert_nil Ractor.select(Ractor::Port.new, timeout: 0)
  end

  def test_select
    a = Ractor::Port.new
    b = Ractor::Port.new
    b << :hello
    assert_equal [b, :hello], Ractor.select(a, b)
    slow = Ractor.new { Ractor.receive }
    fast = Ractor.new { :fast }
    assert_equal [fast, :fast], Ractor.select(slow, fast, a)
    slow << :slow
    assert_equal [slow, :slow], Ractor.select(slow)
    b << :kept
    a.close
    assert_equal Ractor::ClosedError, error_of { Ractor.select(b, a) }.class
    assert_equal :kept, b.receive
    assert_equal "already added", error_of { Ractor.select(b, b) }.message
  end

  def test_monitor
    port = Ractor::Port.new
    good = Ractor.new { Ractor.receive }
    assert_true good.monitor(port)
    good << 1
    assert_equal [good, :exited], port.receive
    bad = Ractor.new { raise "x" }
    error_of { bad.join }
    assert_false bad.monitor(port)
    assert_equal [bad, :aborted], port.receive
  end

  def test_one_ractor_takes_the_value
    r = Ractor.new { [1] }
    assert_equal [1], r.value
    assert_equal "The value was already taken", error_of { r.value }.message
    e = error_of { Ractor.new(r) { |x| x.value }.value }
    assert_equal "Only the successor ractor can take a value", e.cause.message
  end

  def test_move
    long = "x" * 1000
    list = [long, { k: "v" }]
    r = Ractor.new { Ractor.receive }
    r.send(list, move: true)
    assert_equal Ractor::MovedError, error_of { list.size }.class
    assert_equal Ractor::MovedError, error_of { long.size }.class
    assert_equal ["x" * 1000, { k: "v" }], r.value
  end

  def test_a_move_that_fails_leaves_the_object
    long = "x" * 1000
    r = Ractor.new { Ractor.receive }
    assert_equal Ractor::Error, error_of { r.send([long, proc {}], move: true) }.class
    assert_equal 1000, long.size
    r << 1
  end

  def test_shareable
    assert_true [1, 1.5, :a, nil, "a".freeze, [1].freeze, Object, Ractor.current, Ractor::Port.new].all? { |v| Ractor.shareable?(v) }
    assert_false Ractor.shareable?("a")
    assert_false Ractor.shareable?(["a"].freeze)
    deep = { a: ["b", { c: "d" }] }
    assert_true Ractor.shareable?(Ractor.make_shareable(deep))
    assert_true deep[:a][1][:c].frozen?
    kept = ["a"]
    assert_true Ractor.make_shareable(kept, copy: true).frozen?
    assert_false kept.frozen?
    assert_equal Ractor::IsolationError, error_of { Ractor.make_shareable([proc {}]) }.class
    assert_equal 5, Ractor.new(Ractor.make_shareable(nil.instance_exec { proc { 5 } })) { |f| f.call }.value
  end

  def test_shareable_proc
    by = 3
    times = Ractor.shareable_proc { |n| n * by }
    assert_true Ractor.shareable?(times)
    assert_equal 6, times.call(2)
    assert_equal 12, Ractor.new(times) { |f| f.call(4) }.value
    assert_equal [true, 9, true], [Ractor.shareable_lambda { |n| n * by }].flat_map { |f| [f.lambda?, f.call(3), f.frozen?] }
    assert_equal [nil, :me], [Ractor.shareable_proc { self }.call, Ractor.shareable_proc(self: :me) { self }.call]
  end

  def test_storage_is_each_ractors_own
    Ractor[:key] = 1
    assert_equal [nil, 2], Ractor.new { was = Ractor[:key]; Ractor[:key] = 2; [was, Ractor[:key]] }.value
    assert_equal 1, Ractor[:key]
    assert_equal 1, Ractor.store_if_absent(:key) { 9 }
  end

  def test_a_ractor_changes_only_its_own_classes
    assert_equal FrozenError, error_of { Ractor.new { Point.define_method(:extra) { 1 } }.join }.cause.class
    assert_equal FrozenError, error_of { Ractor.new { String.class_eval { def extra = 1 } }.join }.cause.class
    assert_equal FrozenError, error_of { Ractor.new { Point.const_set(:EXTRA, 1) }.join }.cause.class
    assert_equal [4, [1]], Ractor.new { c = Class.new(Point) { @list = [1]; def y = x + 1; def self.list = @list }; [c.new(3).y, c.list] }.value
  end

  def test_a_ractor_in_a_ractor
    assert_equal 42, Ractor.new { Ractor.new(20) { |n| Point.new(n).x + 22 }.value }.value
  end

  def test_other_tasks_run_while_the_main_ractor_waits
    r = Ractor.new { Ractor.receive }
    ticks = 0
    # only the task ends the wait: it has to run meanwhile, however long that takes
    task = Task.new { 5.times { ticks += 1; sleep_ms 5 }; r << :done }
    assert_equal :done, r.value
    assert_equal 5, ticks
    task.join
  end

  def test_many_messages
    port = Ractor::Port.new
    senders = 4.times.map { |i| Ractor.new(port, i) { |to, n| 500.times { |k| to << [n, k] } } }
    last = [-1] * 4
    2000.times do
      from, k = port.receive
      raise "out of order" unless k == last[from] + 1

      last[from] = k
    end
    senders.each(&:join)
    assert_equal [499] * 4, last
  end

  def test_many_ractors
    assert_equal (0...50).sum, 50.times.map { |i| Ractor.new(i) { |n| n } }.sum(&:value)
  end

  def test_a_shareable_proc_goes_on_from_ractor_to_ractor
    add = Ractor.shareable_lambda { |a| a + LIMIT }
    assert_equal [15, true], Ractor.new(add) { |f| [Ractor.new(f) { |g| g.call(5) }.value, Ractor.shareable?(f)] }.value
  end

  def test_a_shareable_proc_with_outer_variables_goes_on
    a = 1
    b = 2
    sum = Ractor.shareable_proc { a + b }
    list = Ractor.shareable_proc { |x, y = 4| z = x; [a, b, z, y] }
    assert_equal [3, [1, 2, 3, 4]], Ractor.new(sum, list) { |f, g| [f.call, g.call(3)] }.value
    assert_equal 3, Ractor.new(sum) { |f| Ractor.new(f) { |g| g.call }.value }.value
    assert_equal 3, Ractor.new(Ractor.shareable_proc(&sum)) { |f| f.call }.value
  end

  def test_a_ractor_in_a_ractor_reads_the_variables_around_both
    a = 1
    b = 2
    assert_equal [1, 2, 3, 4], Ractor.new { c = 3; d = 4; Ractor.new { [a, b, c, d] }.value }.value
    assert_equal [[1, 2, 5, 6]], Ractor.new { [5].map { |x| y = 6; Ractor.new { [a, b, x, y] }.value } }.value
    again = error_of { Ractor.new { c = 3; c = 4; Ractor.new { c }.value }.value }
    assert_equal Ractor::IsolationError, again.cause.class
  end

  # What breaks a rule says so where it does, and does not go on with something else

  def test_a_moved_object_is_gone_whatever_it_shared
    long = "x" * 100
    copy = long.dup
    part = long[10, 80]
    [copy, part].each { |text| Ractor.new { Ractor.receive }.send(text, move: true) }
    assert_equal [Ractor::MovedError] * 2, [copy, part].map { |text| error_of { text.size }.class }
    assert_equal "x" * 100, long
  end

  def test_a_moved_object_is_not_an_empty_one
    text = "abc".dup
    list = [1, 2]
    table = { a: 1 }
    [text, list, table].each { |object| Ractor.new { Ractor.receive }.send(object, move: true) }
    assert_equal TypeError, error_of { "to " + text }.class
    assert_equal Ractor::MovedError, error_of { "to #{text}" }.class
    assert_equal TypeError, error_of { "abc".start_with?(text) }.class
    assert_equal TypeError, error_of { [0] + list }.class
    assert_equal 1, [*list].size # what is left of it, as in CRuby
    assert_equal TypeError, error_of { { b: 2 }.merge(table) }.class
  end

  def test_what_a_copy_would_lack_is_refused
    [1.method(:to_s), Integer.instance_method(:to_s), binding].each do |object|
      assert_equal "can not copy #{object.class} object.", error_of { Ractor.new(object) { |o| o } }.message
    end
  end

  def test_a_hash_that_compares_by_identity_stays_one
    key = "a".dup
    table = {}.compare_by_identity
    table[key] = 1
    assert_equal [true, nil, 1], Ractor.new(table) { |t| [t.compare_by_identity?, t["a"], t[t.keys[0]]] }.value
  end

  def test_every_cause_comes_along
    error = error_of { Ractor.new { Ractor.new { raise ArgumentError, "deep" }.value }.value }
    assert_equal [Ractor::RemoteError, Ractor::RemoteError, ArgumentError, "deep"],
                 [error.class, error.cause.class, error.cause.cause.class, error.cause.cause.message]
  end

  def test_no_tasks_in_a_ractor
    assert_equal Ractor::Error, error_of { Ractor.new { Task.new { 1 } }.value }.cause.class
    assert_equal Ractor::Error, error_of { Ractor.new { Thread.new { 1 } }.value }.cause.class if Object.const_defined?(:Thread)
  end

  def test_require_in_a_ractor
    assert_equal false, Ractor.new { require "ractor" }.value
    assert_equal [:refused, true], Ractor.new { begin; require "no_such_file"; rescue LoadError => e; [:refused, e.message.include?("no_such_file")]; end }.value
  end

  def test_the_name_of_the_program_is_the_main_ractors
    assert_equal Ractor::IsolationError, error_of { Ractor.new { $0 }.value }.cause.class
    assert_equal Ractor::IsolationError, error_of { Ractor.new { $, = "x" }.value }.cause.class
  end

  def test_a_moved_exception_can_not_be_raised
    error = ArgumentError.new("gone")
    Ractor.new { Ractor.receive }.send(error, move: true)
    assert_equal TypeError, error_of { raise error }.class
  end

  # Ten Ractors have to wait for one of their own VM somewhere, where VMs are shared, or in a circle for those of others.
  # It ends, one way or the other
  def test_a_wait_in_c_for_a_ractor_of_the_same_vm_ends
    30.times do
      found = 10.times.map do
        Ractor.new do
          inner = Ractor.new { Ractor.receive }
          begin
            Array.new(1) { inner << 7; inner.value }
          rescue Ractor::Error => e
            e.message.include?("waits for ever") ? [7] : e.message
          end
        end
      end.map(&:value)
      assert_equal [[7]] * 10, found
    end
  end

  class Box
    attr_accessor :it
  end

  # As left in an instance variable, an Array, a Hash and a block

  def test_the_errors_of_the_system_in_a_ractor
    skip "the build has no mruby-errno" unless Object.const_defined?(:Errno)

    # the main Ractor names none of these classes before
    raised, made, named, nested = Ractor.new do
      [begin; raise Errno::EXDEV, "there"; rescue SystemCallError => e; e; end, SystemCallError.new("x", Errno::EDOM::Errno).class,
       begin; Errno::ENOTHING; rescue NameError => e; e.class; end, Ractor.new { Errno::ERANGE.new.class }.value]
    end.value
    assert_equal [Errno::EXDEV, Errno::EDOM, NameError, Errno::ERANGE], [raised.class, made, named, nested]
    assert_equal Errno::EXDEV::Errno, raised.errno
    # where RAM is short, mruby-errno makes them when they are asked for, and Errno itself is open
    closed = [SystemCallError, StandardError, Comparable]
    closed += [Errno, Errno::EXDEV] unless ENV["RACTOR_ERRNO"] == "open"
    assert_equal [], Ractor.new(closed) { |classes| classes.reject(&:frozen?) }.value
    # a class that comes from the main Ractor does not shut it
    made = Array.new(8) { Ractor.new(Errno::EPIPE) { |c| [c, Errno::ENOTEMPTY] } }.map(&:value)
    assert_equal [[Errno::EPIPE, Errno::ENOTEMPTY]] * 8, made
  end

  def test_a_file_that_is_not_there_in_a_ractor
    skip "a Ractor of this build can not use files" unless Ractor.supports?(:file)
    skip "the build has no mruby-errno" unless Object.const_defined?(:Errno)

    assert_equal Errno::ENOENT, Ractor.new { begin; File.open("/no/such/file"); rescue Errno::ENOENT => e; e.class; end }.value
    error = error_of { Ractor.new { File.open("/no/such/file") }.value }
    assert_equal Errno::ENOENT, error.cause.class
  end

  # Runs the block, and the handler for the SIGINT that comes meanwhile
  def with_sigint(handler)
    old = Signal.trap(:INT, handler)
    kill = IO.popen("sleep 0.1; kill -INT $PPID")
    yield
  ensure
    kill.read
    Signal.trap(:INT, old || "DEFAULT")
  end

  # A Ractor that ends when somebody tells it to go on, or else late
  def patient
    ready = Ractor::Port.new
    ractor = Ractor.new(ready) { |port| port << (own = Ractor::Port.new); own.receive(timeout: 3) || :late }
    [ractor, ready.receive]
  end

  class AtOnce < Struct.new(:it)
    def initialize = super(yield)
  end

  def test_a_trap_runs_while_the_main_ractor_waits
    needs_sigint

    waits = {
      value: ->(ractor) { ractor.value }, join: ->(ractor) { ractor.join.value }, select: ->(ractor) { Ractor.select(ractor)[1] },
      # Struct.new calls initialize from C, and the scheduler can not run then
      from_c: ->(ractor) { AtOnce.new { ractor.value }.it }
    }
    ended = waits.map do |name, wait|
      ractor, port = patient
      with_sigint(proc { port << :trapped }) { [name, wait.call(ractor)] }
    end
    assert_equal waits.keys.map { |name| [name, :trapped] }, ended
    port = Ractor::Port.new
    assert_equal :trapped, with_sigint(proc { port << :trapped }) { port.receive(timeout: 3) }
  end

  def test_an_interrupt_ends_a_wait_of_the_main_ractor
    needs_sigint

    [->(ractor) { ractor.value }, ->(ractor) { AtOnce.new { ractor.value } }].each do |wait|
      ractor, port = patient
      raised = with_sigint("DEFAULT") do
        wait.call(ractor)
      rescue Interrupt => e
        e.class
      end
      port << :on
      assert_equal [Interrupt, :on], [raised, ractor.value]
    end
    # what comes together with the exception stays there
    port = Ractor::Port.new
    error = error_of { with_sigint(proc { port << :kept; raise "trapped" }) { AtOnce.new { port.receive } } }
    assert_equal ["trapped", :kept], [error&.message, port.receive(timeout: 0)]
  end

  def left_behind(object)
    box = Box.new
    box.it = object
    held = [box, [object], { it: object }, proc { object }]
    Ractor.new { Ractor.receive }.send(box.it, move: true)
    held
  end

  def needs_checked_moves
    skip "the build does not check moved objects everywhere (RACTOR_MOVED=fast)" unless Ractor.supports?(:checked_moves)
  end

  def none_raised(uses) = uses.map { |use| error_of(&use).class }.reject { |e| [Ractor::MovedError, TypeError].include?(e) }

  def test_a_string_that_is_gone_raises_for_every_reference
    needs_checked_moves

    box, list, table, block = left_behind("abc".dup)
    assert_equal [], none_raised([
      -> { "x" + box.it }, -> { "#{box.it}" }, -> { list.join("-") }, -> { list.pack("a3") }, -> { "abc".start_with?(list[0]) },
      -> { "x" + table[:it] }, -> { "x".dup << block.call }, -> { { "abc" => 1 }[list[0]] }, -> { format("%s", box.it) },
      -> { Integer(list[0]) }, -> { box.it.size }, -> { box.it == "abc" }
    ])
  end

  def test_an_array_that_is_gone_raises_for_every_reference
    needs_checked_moves

    box, list, table, block = left_behind([1, 2])
    # [*box.it] and list.flatten have it as an element
    assert_equal [], none_raised([
      -> { [0] + box.it }, -> { [0].concat(list[0]) }, -> { [*box.it][0].size }, -> { [0].push(*table[:it])[1].size },
      -> { a, b = block.call; a.size }, -> { list.flatten[0].size }, -> { box.it[0] }, -> { box.it.each { } },
      -> { list.each { |a, b| a.size } }, -> { list.to_h }
    ])
  end

  def test_a_hash_that_is_gone_raises_for_every_reference
    needs_checked_moves

    box, list, table, block = left_behind({ a: 1 })
    assert_equal [], none_raised([-> { {}.merge(box.it) }, -> { h = { **list[0] }; h }, -> { table[:it][:a] }, -> { block.call.each { } }])
  end

  # The main Ractor skips the look through its classes when they are as they were. Each of these has to be seen.
  class Changing
    LIST = [1, 2]
    WORDS = ['a'.dup]
    @at = 1
    def self.at = @at
    def self.at=(v)
      @at = v
    end
    def self.name_it = 'first'
    def it = 1
    def late = word_that_comes_later
    def list = LIST
    def words = WORDS
  end

  module ChangingLater
    def extra = 'extra'
  end

  def seen_by_a_ractor(name, on_class = false)
    2.times { Ractor.new { Changing.new.it }.value } # nothing changes between these
    Ractor.new(name, on_class) { |m, c| (c ? Changing : Changing.new).__send__(m) }.value
  rescue Ractor::RemoteError => e
    e.cause.class
  end

  def test_what_changes_between_two_ractors_is_seen
    assert_equal 1, seen_by_a_ractor(:it)
    Changing.class_eval { def it = 2 }
    assert_equal 2, seen_by_a_ractor(:it)

    assert_equal 'first', seen_by_a_ractor(:name_it, true)
    Changing.singleton_class.class_eval { def name_it = 'second' }
    assert_equal 'second', seen_by_a_ractor(:name_it, true)

    assert_equal 1, seen_by_a_ractor(:at, true)
    Changing.at = 2
    assert_equal 2, seen_by_a_ractor(:at, true)

    assert_equal Ractor::IsolationError, seen_by_a_ractor(:list)
    Changing::LIST.freeze
    assert_equal [1, 2], seen_by_a_ractor(:list)

    Changing::WORDS.freeze # what is in it is not
    assert_equal Ractor::IsolationError, seen_by_a_ractor(:words)
    Changing::WORDS[0].freeze
    assert_equal ['a'], seen_by_a_ractor(:words)

    assert_equal NoMethodError, seen_by_a_ractor(:late)
    Object.class_eval { def word_that_comes_later = 'now' }
    assert_equal 'now', seen_by_a_ractor(:late)

    assert_equal NoMethodError, seen_by_a_ractor(:extra)
    Changing.include(ChangingLater)
    assert_equal 'extra', seen_by_a_ractor(:extra)
  end

  def test_pause_answers_what_the_block_does_and_lets_nobody_wait_in_it
    go = Ractor.new { Ractor.receive }
    assert_equal 3, Ractor.pause { Ractor.pause { go << 1 }; 3 }
    assert_equal 1, go.value
    late = Ractor.new { Ractor.receive }
    assert_raise(Ractor::Error) { Ractor.pause { late.join } }
    assert_raise(Ractor::Error) { Ractor.pause { Ractor.receive(timeout: 5) } }
    assert_raise(ArgumentError) { Ractor.pause { raise ArgumentError } }
    late << 2
    assert_equal 2, late.value # none of these has left it paused
  end

  def test_only_the_main_ractor_can_pause
    assert_equal Ractor::Error, error_of { Ractor.new { Ractor.pause { } }.value }.cause.class
  end

  # What a Ractor sees of the main one's classes is how they are when it starts, however they have changed

  class Changing
    NAMES = ["a"]
    def self.names = NAMES
    def value = 1
    def later = Later.new.to_s + "x"
    def patched = "ab".ractor_test_twice
  end

  def seen(&block) = Ractor.new(&block).value

  def test_a_class_that_changes_between_two_ractors
    assert_equal [1, 1], [seen { Changing.new.value }, seen { Changing.new.value }]
    (2..12).each do |n| # a method that is gone leaves its place in memory to the next
      Changing.class_eval { define_method(:value) { n } }
      GC.start
      Changing.class_eval { remove_method(:value) }
      GC.start
      Changing.class_eval { define_method(:value) { n * 10 } }
      assert_equal n * 10, seen { Changing.new.value }
      assert_equal n * 10, seen { Changing.new.value }
    end
  end

  def test_a_constant_that_becomes_shareable_where_it_is
    assert_true error_of { seen { Changing.names } }.is_a?(Ractor::RemoteError)
    Ractor.make_shareable(Changing::NAMES)
    assert_equal ["a"], seen { Changing.names }
    Changing.send(:remove_const, :NAMES)
    Changing.const_set(:NAMES, Ractor.make_shareable(["b"]))
    assert_equal ["b"], seen { Changing.names }
  end

  def test_what_a_class_reaches_comes_later
    assert_true error_of { seen { Changing.new.later } }.is_a?(Ractor::RemoteError)
    assert_true error_of { seen { Changing.new.patched } }.is_a?(Ractor::RemoteError)
    Changing.const_set(:Later, Class.new { def to_s = "later" })
    String.class_eval { def ractor_test_twice = self * 2 }
    assert_equal "laterx", seen { Changing.new.later }
    assert_equal "abab", seen { Changing.new.patched }
    String.class_eval { def ractor_test_twice = self + "!" }
    assert_equal "ab!", seen { Changing.new.patched }
  end

  def test_a_module_and_a_change_that_a_round_does_not_come_to
    other = Module.new { def value = :module }
    assert_equal 5, seen { Aside.new.value }
    Aside.class_eval { def value = 6 }
    seen { Changing.new.class } # this round reaches the one class and not the other
    assert_equal 6, seen { Aside.new.value }
    Aside.prepend(other)
    assert_equal :module, seen { Aside.new.value }
  end

  class Aside
    def value = 5
  end

  def test_garbage_is_collected_while_the_main_ractor_waits
    GC.start
    GC.scheduler_driven = true
    before = ObjectSpace.count_objects[:TOTAL]
    1000.times { |i| Ractor.new(i) { |n| n }.value }
    grown = ObjectSpace.count_objects[:TOTAL] - before
    assert_true grown < 6000
  ensure
    GC.scheduler_driven = false
  end
end
