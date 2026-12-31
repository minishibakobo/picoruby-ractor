# picoruby-ractor-sharing, -active-object and -pipeline: values, objects and stages that Ractors share
require 'ractor'
require 'ractor-sharing'
require 'ractor-active-object'
require 'ractor-pipeline'

LEFT = Ractor::TVar.new(10)
SOLD = Ractor::TVar.new(0)
4.times.map do
  Ractor.new do
    5.times do
      Ractor.atomically do
        if LEFT.value > 0
          LEFT.value -= 1
          SOLD.value += 1
        end
      end
    end
  end
end.each(&:join)
p [LEFT.value, SOLD.value]                  # => [0, 10]

PAGES = Ractor::KeyLockHash.new
p 4.times.map { Ractor.new { 5.times { |i| PAGES.increment("page #{i}") } } }.each(&:join).size   # => 4
p PAGES["page 0"]                           # => 4

class Meter < Ractor::ActiveObject
  def initialize = @seen = []
  async def add(n) = @seen << n
  sync def mean = @seen.sum / @seen.size
end
meter = Meter.new
[10, 20, 30].each { |n| meter.add(n) }
p meter.mean                                # => 20

p Ractor::Pipeline.stream(1..100).filter_pipe(lanes: 2) { |n| n % 7 == 0 }.pipe { |n| n * n }.reduce(0) { |sum, n| sum + n }
