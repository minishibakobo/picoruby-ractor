# Frozen contents that go to other Ractors as copies, and long Strings, whose bytes all read in one place.
class FrozenTest < Picotest::Test
  TABLE = Ractor.make_shareable(Hash[(0...3000).map { |i| ["key#{i}", { "id" => i, "tags" => ["a#{i}", i * 0.5, nil, true] }] }])
  LONG = Ractor.make_shareable("héllo wörld " * 500)
  ROWS = Ractor.make_shareable((0...2000).map { |i| [i, "row #{i} is rather long to be embedded"] })

  # What making these left behind: a VM can not collect it for another, and a board has no memory to spare.
  def setup = GC.start

  def test_every_ractor_reads_it
    sums = Array.new(8) { |n| Ractor.new(n) { |k| (0...3000).sum { |i| TABLE["key#{i}"]["id"] } + TABLE["key#{k}"]["tags"].size } }.map(&:value)
    assert_equal [2999 * 1500 + 4] * 8, sums
    assert_equal 3000, Ractor.new { TABLE.size }.value
  end

  def test_is_of_the_usual_classes_and_answers_as_they_do
    got = Ractor.new(TABLE, LONG, ROWS) do |t, s, r|
      [t.class, s.class, r.class, t.is_a?(Hash), Hash === t, t.frozen?, t["key7"]["tags"], t.key?("nope"), t.keys.size,
       s.size, s[1], s[0, 5], s.upcase[0, 3], s.index("w"), s == "héllo wörld " * 500, s.hash == ("héllo wörld " * 500).hash,
       r[5], r[-1][0], r.first(2).size, r[10, 100].size, r.map { |x| x[0] }.sum, r.to_a.size, "#{r[3][1]}!", r.include?(r[3])]
    end.value
    here = [Hash, String, Array, true, true, true, ["a7", 3.5, nil, true], false, 3000,
            6000, "é", "héllo", "HÉL", 6, true, true,
            [5, "row 5 is rather long to be embedded"], 1999, 2, 100, 1999000, 2000, "row 3 is rather long to be embedded!", true]
    assert_equal here, got
  end

  def test_can_not_be_changed_but_its_copies_can
    got = Ractor.new(TABLE, LONG, ROWS) do |t, s, r|
      errors = [-> { t["x"] = 1 }, -> { t["key1"]["id"] = 1 }, -> { s << "x" }, -> { r << 1 }, -> { r[0] << 1 }, -> { r.sort! },
                -> { t.delete("key1") }, -> { s.upcase! }, -> { r.map!(&:to_s) }].map do |change|
        change.call
        :changed
      rescue => e
        e.class
      end
      h = t.dup
      h["x"] = 1
      z = s.dup
      z << "tail"
      a = r.dup
      a << 1
      a.shift
      part = s[2, 3000]
      part << "!"
      tail = r[1000, 500]
      tail << 9
      [errors, h.size, t.size, z.size, s.size, a.size, r.size, part[-1], tail.size, r[1000][0]]
    end.value
    assert_equal [[FrozenError] * 9, 3001, 3000, 6004, 6000, 2000, 2000, "!", 501, 1000], got
  end

  # The substring, the row and the value outlive what they come from.
  def test_a_part_keeps_the_whole
    r = Ractor.new do
      table = Ractor.receive
      row = table["rows"][1500]
      part = table["text"][100, 5000]
      table = nil
      junk = nil
      30.times { junk = Array.new(2000) { |i| "junk #{i}" }; GC.start }
      [row, part.size, part[0, 7], junk.size]
    end
    r.send(Ractor.make_shareable({ "rows" => Array.new(2000) { |i| [i, "value #{i}" * 5] }, "text" => "abcdefg" * 1000 }))
    GC.start
    assert_equal [[1500, "value 1500" * 5], 5000, "cdefgab", 2000], r.value
  end

  def test_what_can_not_be_shared_is_copied_with_what_can
    big = Ractor.make_shareable(["x" * 3000, "y" * 3000])
    point = Ractor.make_shareable({ a_rather_unusual_name_for_a_symbol: big, 1..2 => "range", "default" => Struct.new(:a).new(1) })
    got = Ractor.new(point) { |h| [h[:a_rather_unusual_name_for_a_symbol].map(&:size), h[1..2], h["default"].a, h.frozen?] }.value
    assert_equal [[3000, 3000], "range", 1, true], got
    ring = ["z" * 2000]
    ring << ring
    Ractor.make_shareable(ring)
    assert_equal [2, true], Ractor.new(ring) { |a| [a.size, a[1].equal?(a)] }.value
    counts = Ractor.make_shareable(Hash.new(7).merge!({ "k" => "v" * 2000 }))
    assert_equal ["v", nil], Ractor.new(counts) { |h| [h["k"][0], h["none"]] }.value.then { |a, b| [a, b == 7 ? nil : b] }
  end

  def test_a_region_inside_another
    inner = Ractor.make_shareable(Array.new(300) { |i| "inner #{i}" })
    outer = Ractor.make_shareable({ "inner" => inner, "more" => "m" * 2000 })
    inner = nil
    r = Ractor.new(outer) { |o| i = o["inner"]; o = nil; 20.times { GC.start; Array.new(500) { |k| k.to_s * 3 } }; [i.size, i[299]] }
    assert_equal [300, "inner 299"], r.value
    assert_equal "inner 0", outer["inner"][0]
  end

  def test_goes_on_from_ractor_to_ractor
    first = Ractor.new { Ractor.make_shareable(Array.new(1000) { |i| "made elsewhere #{i}" }) }
    list = first.value
    assert_equal ["made elsewhere 999"] * 6, Array.new(6) { Ractor.new(list) { |a| Ractor.new(a) { |b| b.last }.value } }.map(&:value)
  end

  def test_stays_apart_from_what_is_not_frozen
    list = Array.new(500) { |i| "open #{i}" }
    r = Ractor.new(list) { |a| a << "mine"; a[0] << "!"; [a.size, a[0]] }
    assert_equal [501, "open 0!"], r.value
    assert_equal [500, "open 0"], [list.size, list[0]]
  end

  def test_a_long_string_outlives_its_sender
    make = -> { Ractor.new { Ractor.make_shareable("0123456789" * 1000) }.value }
    texts = Array.new(5) { make.call }
    junk = nil
    5.times { junk = Array.new(2000) { |i| "junk #{i}" }; GC.start }
    assert_equal [10_000] * 5, texts.map(&:size)
    assert_equal ["89012"] * 5, texts.map { |text| text[9988, 5] }
    assert_equal 2000, junk.size
  end

  # The last one that has the bytes gives them back to where they came from: the String's own, and those of a copy.
  def test_the_bytes_of_long_strings_are_given_back
    turn = Ractor.shareable_proc do
      30.times do |i|
        own = "own #{i} " * 500
        part = ("#{i} whole " * 1000)[3, 4000]
        sizes = Ractor.new(own.freeze, part.freeze) { |a, b| [a.size, b.size] }.value
        raise "#{sizes}" unless sizes == [own.size, 4000]

        own = part = nil
        GC.start
      end
      :done
    end
    assert_equal [:done, :done], [turn.call, Ractor.new(turn) { |t| t.call }.value]
  end

  def test_a_long_string_that_is_part_of_another
    whole = ("abcdefghij" * 1000).freeze
    part = whole[5, 5000].freeze
    sizes = Ractor.new(whole, part) { |a, b| [a.size, b.size, b[0, 3], a[0, 3]] }.value
    assert_equal [10_000, 5000, "fgh", "abc"], sizes
    assert_equal "fgh", Ractor.new(part) { |b| Ractor.new(b) { |c| c[0, 3] }.value }.value
    assert_equal "abc", whole[0, 3]
  end

  def test_a_long_string_as_a_key_and_with_a_class_of_its_own
    text = ("k" * 2000).freeze
    assert_equal 7, Ractor.new({ text => 7 }.freeze, text) { |h, k| h[k] }.value
    assert_true Ractor.new(text) { |a| a == "k" * 2000 && a.hash == ("k" * 2000).hash }.value
  end
end
