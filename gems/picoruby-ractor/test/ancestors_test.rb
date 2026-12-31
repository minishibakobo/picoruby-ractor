# Code that belongs to a module among the ancestors of a class: a method found there runs under the module's place in
# their chain, which is not the module itself.
class AncestorsTest < Picotest::Test
  module Shelf
    SIZE = 5
    def size_in_a_ractor = Ractor.new { SIZE }.value
    def write(name) = class_eval("def #{name} = SIZE", __FILE__, __LINE__)
  end

  class Box
    include Shelf
    extend Shelf
    write :size
    def twice(n) = n * 2
  end

  module Lid
  end

  class Crate
    prepend Lid
    DEPTH = 6
    def depth_in_a_ractor = Ractor.new { DEPTH }.value
  end

  def test_a_ractor_made_in_a_module_among_the_ancestors
    assert_equal 5, Box.new.size_in_a_ractor
    assert_equal 5, Box.size_in_a_ractor
    assert_equal 6, Crate.new.depth_in_a_ractor
  end

  def test_a_class_with_a_method_that_a_module_wrote
    assert_equal [5, 8], Ractor.new { [Box.new.size, Box.new.twice(4)] }.value
  end
end
