# Puts the firmware that checks the port on a board, and says whether it passed. It needs only the Ruby of macOS.
#   ruby board.rb FILE.uf2 [SHA-256]
# 1. Waits for a board in BOOTSEL mode, 5 minutes at most   2. copies the file to it
# 3. reads the USB serial ports that are new after that, 4 minutes at most, until the report is complete
# What the board says is also written beside the UF2, in FILE.log. The exit status is 0 when the board says RESULT PASS and skipped nothing.
require 'digest'
require 'fileutils'

uf2, sum = ARGV
abort 'usage: ruby board.rb FILE.uf2 [SHA-256]' unless uf2 && File.file?(uf2)
abort 'the SHA-256 of the file is another one: nothing was written' if sum && Digest::SHA256.file(uf2).hexdigest != sum

VOLUME = ENV.fetch('RP2350_VOLUME', '/Volumes/RP2350')
PORTS = '/dev/cu.usbmodem*'

def wait(seconds, what)
  limit = Time.now + seconds
  until (found = yield)
    abort "#{what}: not after #{seconds} seconds" if Time.now > limit
    sleep 0.5
  end
  found
end

puts 'Hold BOOTSEL on the board, connect its USB cable, and let go.'
wait(300, 'a board in BOOTSEL mode') { File.file?("#{VOLUME}/INFO_UF2.TXT") }
abort "#{VOLUME} is not an RP2350: nothing was written" unless File.read("#{VOLUME}/INFO_UF2.TXT").include?('RP2350')
before = Dir[PORTS]
puts 'Writing. The board then starts by itself, and macOS may say that the disk was not ejected properly.'
begin
  File.binwrite("#{VOLUME}/firmware.uf2", File.binread(uf2))
rescue SystemCallError => e
  puts "(the board went away as the copy ended: #{e.class})"
end

names = wait(30, 'the serial port of the board') { (Dir[PORTS] - before).then { |new| new unless new.empty? } }
sleep 1 # all three of them
names |= Dir[PORTS] - before
ports = names.map do |name|
  system('stty', '-f', name, 'raw', '-echo')
  File.open(name, File::RDWR | File::NOCTTY | File::NONBLOCK)
end
puts "Reading #{names.join(' ')}"
text = Hash.new { |h, port| h[port] = +'' }
limit = Time.now + 240
report = nil
until report || Time.now > limit
  (IO.select(ports, nil, nil, 1) || [[]])[0].each do |port|
    piece = port.read_nonblock(4096, exception: false)
    next unless piece.is_a?(String)

    print piece
    text[port] << piece
  rescue EOFError, SystemCallError
    abort 'the board went away'
  end
  report = text.each_value.filter_map { |t| t.b.gsub("\r", '')[/^== report\n.*?^== end$/m] }.first
end
File.binwrite("#{uf2}.log", text.values.join("\n== another port\n"))
abort "\nno complete report after 4 minutes. What came is in #{uf2}.log" unless report

puts '', '', report
abort 'something could not be checked on this board' if report.match?(/^SKIP /)
exit report.match?(/^RESULT PASS$/)
