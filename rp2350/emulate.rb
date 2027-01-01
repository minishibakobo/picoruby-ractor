# Runs the firmware that checks the port in an emulator of the RP2350, and says whether it passed.
#   ruby rp2350/emulate.rb FILE.uf2 [SECONDS]
# It needs rp2350sim (https://github.com/akhenakh/rp2350sim, we used 1309313) in PATH, or its path in RP2350SIM.
# The UART of the emulator can not hear itself: the check then says SKIP UART, and only a board can tell.
# SECONDS are those of the chip's clock (120).
require 'open3'

uf2, seconds = ARGV
out, log, status = Open3.capture3(ENV.fetch('RP2350SIM', 'rp2350sim'), '-fw', uf2, '-seconds', seconds || '120', '-cyw43439',
                                  '-expect', '== end', '-stop-on-expect', '-log-format', 'text')
report = out.b.gsub("\r", '')[/^== report\n.*?^== end$/m]
puts report || out, log.lines.last(12)
abort "the emulator ended with #{status.exitstatus}" unless status.success?
exit report.to_s.match?(/^RESULT PASS$/)
