class PipelineTest < Picotest::Test
  include Ractor::Pipeline

  def test_a_source_of_lines_and_several_lanes
    rows = Array.new(60) { |i| "#{i % 4},#{i}\n" }
    if File.respond_to?(:foreach)
      path = "/tmp/ractor_pipeline_test.csv"
      File.write(path, rows.join)
      rows = File.foreach(path)
    end # the File of a board has neither
    sums = stream(rows, batch: 7)
      .pipe(lanes: 3) { |row| row.split(",").map(&:to_i) }
      .filter_pipe { |shop, _| shop > 1 }
      .reduce({}) { |all, (shop, sales)| all.merge(shop => all.fetch(shop, 0) + sales) }
    assert_equal({ 2 => 450, 3 => 465 }, sums)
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
