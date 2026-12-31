class PipelineTest < Picotest::Test
  include Ractor::Pipeline

  def test_example_pipeline
    path = "/tmp/ractor_pipeline_test.txt"
    File.open(path, "w") { |f| 300.times { |i| f.puts(i % 3 == 0 ? "line #{i} foo bar" : "nothing") } }
    result = stream(File.foreach(path)).
      filter_pipe(lanes: 4){ it.include?("foo") }.
      reduce([0, 0, 0]) do |(lines, words, bytes), line|
        [lines + 1, words + line.scan(/\S+/).size, bytes + line.bytesize]
      end
    lines = File.readlines(path).select { |line| line.include?("foo") }
    assert_equal [100, 400, lines.sum(&:bytesize)], result
  end

  def test_stages_in_a_row
    assert_equal [4, 8], stream([1, 2, 3, 4]).filter_pipe { it.even? }.pipe { it * 2 }.to_a
    assert_equal [1, 1, 2], stream([1, 2]).flat_pipe { |n| [n] * (3 - n) }.to_a.sort
    assert_equal (1..100).sum * 2, stream(1..100, batch: 10).pipe(lanes: 3) { it * 2 }.reduce(0) { |a, b| a + b }
  end

  def test_an_endless_source
    assert_equal [2, 4, 6], stream(1..).pipe { it * 2 }.first(3)
  end

  def test_a_block_that_raises
    error = begin
      stream([1]).pipe { raise ArgumentError, "no" }.to_a
    rescue => e
      e
    end
    assert_equal [ArgumentError, "no"], [error.class, error.message]
  end
end
