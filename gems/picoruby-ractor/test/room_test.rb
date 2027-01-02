# Large constants, which a Ractor has from the first time that it reads them, and Ractors that need more memory together
# than there is.
class RoomTest < Picotest::Test
  ROWS = Ractor.make_shareable(Hash[Array.new(3000) { |i| ["key#{i}", { "id" => i, "tags" => ["a#{i}", i * 0.5, nil, true] }] }])

  def setup = GC.start

  def limited_heap?
    Object.const_defined?(:PicoRubyVM) && PicoRubyVM.memory_statistics[:allocator] == :ESTALLOC
  end

  def test_a_large_constant_is_found_where_it_belongs
    assert_equal ["inner 1", "mixed 2", "inherited 3", "outer 4"], Ractor.new { RoomPlace.new.all }.value
    assert_equal ["inner 7", "inner 8"], Ractor.new { [RoomPlace.new.name(7), RoomPlace::Inside.new.name(8)] }.value
    assert_equal "inner 9", Ractor.new { RoomPlace.const_get(:ROOM_NAMES)[9] }.value
  end

  def test_a_large_constant_counts_as_defined_before_it_is_read
    got = Ractor.new do
      before = RoomPlace.new.there
      [before, RoomPlace.const_defined?(:ROOM_NAMES), RoomPlace.constants.include?(:ROOM_NAMES), RoomPlace::ROOM_NAMES.size, RoomPlace.new.there]
    end.value
    defined = ["constant", "constant", "constant", nil]
    assert_equal [defined, true, true, 400, defined], got
  end

  def test_a_large_constant_is_one_object_and_frozen
    assert_equal [true, FrozenError], (Ractor.new do
      a = RoomPlace::ROOM_NAMES
      error = begin
        a << 1
      rescue => e
        e.class
      end
      [a.equal?(RoomPlace::ROOM_NAMES), error]
    end.value)
  end

  def test_a_large_constant_goes_on_to_the_next_ractor
    assert_equal ["inner 1", "mixed 2", "inherited 3", "outer 4", "inner 0"], Ractor.new { RoomPlace.new.from_another }.value
  end

  def test_a_large_constant_that_can_change_raises
    error = begin
      Ractor.new { RoomPlace.new.open }.value
    rescue Ractor::RemoteError => e
      e.cause
    end
    assert_equal Ractor::IsolationError, error.class
  end

  # Each has to hold a copy of ROWS, and a board has no memory for all of them at once.
  def test_more_ractors_than_there_is_room_for
    got = Array.new(12) { |n| Ractor.new(n) { |k| ROWS["key#{k}"]["id"] + ROWS.size } }.map(&:value)
    assert_equal Array.new(12) { |n| 3000 + n }, got
  end

  # The same as arguments and as messages, and with Ractors that wait for each other meanwhile.
  def test_large_messages_for_many
    ractors = Array.new(6) { |n| Ractor.new(n) { |k| Ractor.receive["key#{k}"]["id"] } }
    ractors.each { |r| r.send(ROWS) }
    assert_equal [0, 1, 2, 3, 4, 5], ractors.map(&:value)
  end

  def test_one_that_takes_all_memory_ends_with_an_exception
    skip "the memory of this build has no limit of its own" unless limited_heap?
    cause = begin
      Ractor.new do
        list = []
        list << ("x" * 900 + list.size.to_s) while true
      end.value
    rescue Ractor::RemoteError => e
      e.cause
    end
    assert_equal NoMemoryError, cause.class
    GC.start
    assert_equal 3, Ractor.new { 1 + 2 }.value
  end

  def free_memory
    GC.start
    PicoRubyVM.memory_statistics[:free]
  end

  # Its memory is there for the others when they hear of its end, also where it shares its VM and nothing runs there any more.
  def test_the_memory_of_one_that_ended_is_free
    skip "the memory of this build has no limit of its own" unless limited_heap?
    Ractor.new { 1 }.value
    before = free_memory
    rows = before / 3000
    left = []
    assert_equal rows, Ractor.new(rows) { |n| Array.new(n) { |i| "x" * 900 + i.to_s }.size }.value
    left << free_memory
    error = begin
      Ractor.new(rows) { |n| raise Array.new(n) { |i| "x" * 900 + i.to_s }.size.to_s }.value
    rescue Ractor::RemoteError => e
      e.cause.message
    end
    assert_equal rows.to_s, error
    left << free_memory
    assert_equal rows / 2, Ractor.new(Array.new(rows / 2) { |i| "x" * 900 + i.to_s }) { |given| given.size }.value
    left << free_memory
    assert_equal [], left.select { |free| free < before - before / 10 }
  end
end

ROOM_NAMES = Ractor.make_shareable(Array.new(400) { |i| "outer #{i}" })

module RoomMixin
  MIXED = Ractor.make_shareable(Array.new(400) { |i| "mixed #{i}" })
end

class RoomBase
  INHERITED = Ractor.make_shareable(Array.new(400) { |i| "inherited #{i}" })
end

class RoomPlace < RoomBase
  include RoomMixin

  ROOM_NAMES = Ractor.make_shareable(Array.new(400) { |i| "inner #{i}" })
  OPEN = Array.new(400) { |i| "open #{i}" }

  class Inside
    def name(i) = ROOM_NAMES[i]
  end

  def name(i) = ROOM_NAMES[i]
  def all = [ROOM_NAMES[1], MIXED[2], INHERITED[3], ::ROOM_NAMES[4]]
  def there = [defined?(ROOM_NAMES), defined?(MIXED), defined?(INHERITED), defined?(NOWHERE)]
  def open = OPEN[0]
  def from_another = Ractor.new { RoomPlace.new.all + RoomPlace::ROOM_NAMES.first(1) }.value
end
