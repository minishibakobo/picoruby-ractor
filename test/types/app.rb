# What Steep finds in a program with Ractors. test/types.rb expects a report on each line that ends in "wrong", and on no
# other.

port = Ractor::Port.new #: Ractor::Port[Integer]
Ractor.new(port) { |to| to << 1 }
port << 2
port << "two" # wrong

number = port.receive
number + 1
number.upcase # wrong

late = port.receive(timeout: 0.1)
late + 1 # wrong
late + 1 if late

found = Ractor.select(port, timeout: 1)
found[1] # wrong
found&.last

Ractor.supports?(:socket)
Ractor.supports?("socket") # wrong
Ractor.new { 1 }.values # wrong
Ractor.new(names: "a") { 1 } # wrong
Ractor.make_shareable([1]).first&.succ

total = Ractor::TVar.new(0)
Ractor.atomically { total.value += 1 }
total.value = "many" # wrong

stock = Ractor::KeyLockHash.new({ "apple" => 3 })
stock["apple"].succ # wrong
stock.fetch("apple").succ
stock.store("apple", 1) # wrong

prices = Ractor::Table.new({ "apple" => 120 })
prices["apple"]
prices.size.succ
prices["pear"] = 90 # wrong
Ractor::Table.new("apple") # wrong
