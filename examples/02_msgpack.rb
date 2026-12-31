# picoruby-msgpack is plain Ruby: a Ractor brings in its module by itself when the block names it.
require 'ractor'
require 'msgpack'

packets = Array.new(4) { |i| MessagePack.pack(Array.new(200) { |k| { "sensor" => i, "at" => k, "temp" => 20.0 + k * 0.01 } }) }

ractors = packets.map do |bytes|
  Ractor.new(bytes) do |b|
    rows = MessagePack.unpack(b)
    [rows[0]["sensor"], rows.sum { |row| row["temp"] } / rows.size]
  end
end
ractors.each { |r| sensor, mean = r.value; puts "sensor #{sensor}: #{(mean * 1000).round / 1000.0}" }   # => 20.995 each
