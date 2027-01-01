# Ractor::Table: read by all Ractors in one place
class TableTest < Picotest::Test
  ROWS = (0...3000).map { |i| ["key#{i}", { "id" => i, "tags" => ["a#{i}", i * 0.5, nil, true], sym: :"value#{i % 7}" }] }.to_h
  TABLE = Ractor::Table.new(ROWS)

  def error_of
    yield
    nil
  rescue => e
    e
  end

  def test_answers_as_the_hash_does
    row = TABLE["key7"]
    assert_equal [3000, 7, "a7", 3.5, nil, true, :value0], [TABLE.size, row["id"], *row["tags"].to_a, row[:sym]]
    assert_equal [nil, nil, nil, nil], [TABLE["nope"], TABLE[:key7], TABLE[7], TABLE[nil]]
    assert_equal [true, false, true, false], [TABLE.key?("key2999"), TABLE.key?("key3000"), TABLE.hash?, row["tags"].hash?]
    assert_equal ROWS, TABLE.to_h
    assert_equal ROWS.keys, TABLE.keys
    assert_equal 2999 * 1500, TABLE.sum { |_, r| r["id"] }
  end

  def test_an_array
    t = Ractor::Table.new([1, "two", [3, [4]], { 5 => 6 }])
    assert_equal [1, "two", 4, 6, 4, nil, nil], [t[0], t[1], t.dig(2, 1, 0), t[-1][5], t.size, t[4], t[-5]]
    assert_equal [1, "two", [3, [4]], { 5 => 6 }], t.to_a
    assert_equal [:none, 9, IndexError], [t.fetch(10, :none), t.fetch(8) { |i| i + 1 }, error_of { t.fetch(10) }.class]
  end

  def test_all_kinds_of_keys
    h = { nil => 1, true => 2, false => 3, 4 => 5, -4 => 6, 1.5 => 7, "s" => 8, s: 9, "" => 10, "long " * 50 => 11 }
    t = Ractor::Table.new(h)
    assert_equal h.values, h.keys.map { |k| t[k] }
    assert_equal h, t.to_h
  end

  def test_every_ractor_reads_it
    sums = Array.new(8) { |n| Ractor.new(n, TABLE) { |k, t| (0...3000).sum { |i| t["key#{i}"]["id"] } + t["key#{k}"]["tags"].size } }.map(&:value)
    assert_equal [2999 * 1500 + 4] * 8, sums
    assert_equal 3000, Ractor.new { TABLE.size }.value
  end

  def test_is_shareable_and_so_is_a_part
    assert_true Ractor.shareable?(TABLE)
    row = TABLE["key5"]
    assert_equal [5, true], Ractor.new(row) { |r| [r["id"], r.is_a?(Ractor::Table)] }.value
    assert_true Ractor.new(row) { |r| r }.value == row
    assert_equal 5, Ractor.new([row, { TABLE => 1 }.size]) { |r, _| Ractor.new(r) { |x| x["id"] }.value }.value
  end

  # The String and the row outlive the table that they come from.
  def test_a_part_keeps_the_whole
    r = Ractor.new do
      t = Ractor.receive
      row = t["rows"][1500]
      text = t["text"]
      part = text[100, 5000]
      t = text = nil
      junk = nil
      20.times { junk = Array.new(2000) { |i| "junk #{i}" }; GC.start }
      [row.to_a, part.size, part[0, 7], junk.size]
    end
    r.send(Ractor::Table.new({ "rows" => Array.new(2000) { |i| [i, "value #{i}" * 5] }, "text" => "abcdefg" * 1000 }))
    GC.start
    assert_equal [[1500, "value 1500" * 5], 5000, "cdefgab", 2000], r.value
  end

  def test_does_not_follow_later_changes
    h = { "a" => ["b"] }
    t = Ractor::Table.new(h)
    h["a"] << "c"
    h["d"] = 1
    assert_equal [["b"], nil], [t["a"].to_a, t["d"]]
    copy = t.to_h
    copy["a"][0] << "!"
    assert_equal ["b!", "b"], [copy["a"][0], t["a"][0]]
    assert_equal FrozenError, error_of { t["a"][0] << "x" }.class
  end

  def test_refuses_what_it_can_not_have
    ring = []
    ring << ring
    assert_equal [Ractor::Error] * 5,
                 [[proc {}], { [1] => 2 }, [1..2], [Object.new], [Hash.new(1)]].map { |x| error_of { Ractor::Table.new(x) }.class }
    assert_equal [ArgumentError, TypeError], [error_of { Ractor::Table.new(ring) }.class, error_of { Ractor::Table.new(1) }.class]
  end

  def test_many_come_and_go
    n = (1..300).sum { |i| Ractor::Table.new({ "i" => i, "text" => "x" * 2000 })["text"].size }
    assert_equal 600_000, n
    got = Array.new(20) { |i| Ractor.new(Ractor::Table.new([[i] * 200])) { |t| t[0][199] } }.map(&:value)
    assert_equal (0...20).to_a, got
  end
end
