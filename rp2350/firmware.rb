# Builds R2P2 with Ractors for an RP2350, and prints where the UF2 is.
#   ruby rp2350/firmware.rb PICORUBY [check]
# check: the firmware that checks the port by itself, in place of the shell (rp2350/check.rb)
# PICORB_BOARD (pico2_w), PICORUBY_RACT and RACTOR_LEAVE_OUT are for rp2350/build_config.rb.
require 'digest'
require 'fileutils'

here = __dir__
picoruby = File.expand_path(ARGV.fetch(0))
check = ARGV[1] == 'check'
board = ENV['PICORB_BOARD'] ||= 'pico2_w'
ENV['RACTOR_CHECK'] = check ? '1' : '0'
ENV['MRUBY_CONFIG'] = "#{here}/build_config.rb"
r2p2 = "#{picoruby}/mrbgems/picoruby-r2p2"
sdk = ENV['PICO_SDK_PATH'] ||= "#{r2p2}/lib/pico-sdk"
library = "#{picoruby}/build/r2p2-picoruby-#{board}"
out = "#{picoruby}/build/ractor-rp2350/#{board}#{'-check' if check}"
FileUtils.mkdir_p out

def sh(*command, **options) = system(*command, **options) || abort("failed: #{command.join(' ')}")

sh 'rake', 'all', chdir: picoruby

gem = r2p2
if check # CMake compiles mrblib/main_task.rb of this directory
  gem = "#{out}/gem"
  FileUtils.rm_rf gem
  FileUtils.mkdir_p "#{gem}/mrblib"
  %w[cmake include lib ports].each { |name| FileUtils.ln_s "#{r2p2}/#{name}", "#{gem}/#{name}" }
  FileUtils.cp "#{here}/check.rb", "#{gem}/mrblib/main_task.rb"
end

defines = {
  CMAKE_PROJECT_INCLUDE: "#{here}/ractor.cmake", CMAKE_BUILD_TYPE: 'Release', NDEBUG: 1,
  PICORUBY_ROOT: picoruby, R2P2_GEM_DIR: gem, MRUBY_CONFIG: File.basename(library),
  EXTRA_LIBRARY_PATH: "#{library}/lib", EXTRA_INCLUDE_DIR: "#{library}/include",
  PICO_PLATFORM: 'rp2350', PICO_BOARD: board, PICO_SDK_PATH: sdk, PICORB_VM_MRUBY: 1, PICO_CYW43_SUPPORTED: 1,
  R2P2_NAME: check ? 'RACTOR-CHECK' : 'R2P2-RACTOR', R2P2_BOARD_NAME: board.upcase,
  R2P2_VERSION: File.read("#{picoruby}/include/version.h")[/PICORUBY_VERSION "(.+?)"/, 1]
}
defines[:USE_WIFI] = 1 if board.end_with?('_w')
if check
  defines[:RACTOR_SOURCES] = "#{here}/check/ports/rp2350/check_port.c"
  defines[:RACTOR_WRAPS] = 'est_malloc;est_calloc;est_realloc;est_free'
end
FileUtils.rm_f Dir["#{out}/*.{uf2,elf}"]
sh 'cmake', '-S', "#{r2p2}/cmake", '-B', out, *defines.map { |name, value| "-D#{name}=#{value}" }
sh 'cmake', '--build', out, '-j', ENV.fetch('JOBS', '4')

Dir["#{out}/*.uf2"].each { |uf2| puts "UF2 #{uf2}", "SHA-256 #{Digest::SHA256.file(uf2).hexdigest}" }
