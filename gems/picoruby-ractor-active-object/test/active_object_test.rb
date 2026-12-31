MAIN = self

class ActiveObjectTest < Picotest::Test
  class Counter < Ractor::ActiveObject
    def initialize = @counts = Hash.new(0)
    async def hit(path) = @counts[path] += 1
    sync  def top(n) = @counts.max_by(n) { _2 }
    sync  def fail = raise(ArgumentError, "no")
    future def later(x) = x * 2
  end

  COUNTER = Counter.new

  def test_several_ractors_send_to_one_object
    4.times.map { |i|
      Ractor.new(i) { |id| 10.times { |j| COUNTER.hit(j.even? ? "/" : "/item/#{id}") } }
    }.each(&:join)
    assert_equal [["/", 20]], COUNTER.top(1)
  end

  LOG = Ractor::ActorHash.new

  def test_a_block_runs_where_the_hash_is
    3.times.map { |i|
      Ractor.new(i) { |id| LOG.async_call(id) { |h, me| h[me] = me * me } }
    }.each(&:join)
    assert_equal [0, 1, 4], LOG.call { |h| h.values.sort }
  end

  def test_an_exception_reaches_the_caller
    error = begin
      COUNTER.fail
    rescue => e
      e
    end
    assert_equal [ArgumentError, "no"], [error.class, error.message]
  end

  def test_future
    assert_equal 42, COUNTER.later(21).value
  end

  def test_actor_hash
    h = Ractor::ActorHash.new(a: 1)
    h.increment(:a, 4)
    assert_equal 5, h[:a]
    assert_equal [:a], h.keys
    assert_equal :none, h.fetch(:b, :none)
  end

  # The build turns it off while it puts the files of ractor-sharing in
  def test_require_relative_is_as_before
    assert_false MAIN.singleton_methods.include?(:require_relative)
  end
end
