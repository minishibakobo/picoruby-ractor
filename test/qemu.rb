# Runs a Ruby program on R2P2-ESP32 in QEMU (ESP32-S3) as /home/app.rb and prints what it writes to the console.
#   ruby test/qemu.rb R2P2_ESP32_BUILD_DIR program.rb [args]
# The exit status: 0 when the program came to its end, 1 after an exception, 2 when the chip crashed.
# Needs ESP-IDF's environment (export.sh). QEMU_LIMIT is the seconds it may take (120). QEMU_LOG=1 shows the boot too.
require 'fileutils'
require 'json'
require 'tmpdir'

build, program, *args = ARGV
START, FINISH, FAILED = %w[@@start@@ @@finish@@ @@failed@@]
STORAGE = 0x210000 # where picoruby-littlefs has it, whatever partitions.csv says

Dir.mktmpdir do |dir|
  home = File.join(dir, 'storage/home')
  # what the first boot wrote (/bin and so on), kept in the build directory: later boots only check it
  seen = File.join(build, 'qemu_storage')
  FileUtils.cp_r(seen, File.join(dir, 'storage')) if File.exist?(seen)
  FileUtils.mkdir_p([home, File.join(dir, 'storage/tmp')])
  File.write(File.join(home, 'program.rb'), "ARGV = #{args.inspect} unless #{args.empty?}; " + File.read(program, encoding: 'UTF-8'))
  File.write(File.join(home, 'app.rb'), <<~RUBY)
    puts '#{START}'
    begin
      load '/home/program.rb'
      puts '', '#{FINISH}'
    rescue Exception => e
      puts '', "\#{e.message} (\#{e.class})", (e.backtrace || []).join("\\n"), '#{FAILED}'
    end
  RUBY
  littlefs = Dir[File.join(build, 'littlefs_py_venv/bin/littlefs-python')].first or abort 'no littlefs-python: build first'
  system(littlefs, 'create', File.join(dir, 'storage'), File.join(dir, 'storage.bin'), '--fs-size=0x100000', '--name-max=64',
         '--block-size=4096', out: File::NULL) or abort 'littlefs-python failed'

  flash = "\xFF".b * (4 << 20)
  JSON.parse(File.read(File.join(build, 'flasher_args.json')))['flash_files'].each do |at, file|
    image = File.binread(File.join(build, file))
    flash[Integer(at, 16), image.size] = image
  end
  flash[STORAGE, 1 << 20] = File.binread(File.join(dir, 'storage.bin'))
  File.binwrite(File.join(dir, 'flash.bin'), flash)
  # the eFuses of a chip v0.3 with BLK_VERSION_MAJOR = 1, as rake native:qemu_efuse burns it: the ADC does not calibrate
  efuse = "\0".b * 1024
  efuse.setbyte(38, 12)
  efuse.setbyte(64, 1)
  File.binwrite(File.join(dir, 'efuse.bin'), efuse)

  log = File.join(dir, 'console')
  File.write(log, '')
  pid = spawn('qemu-system-xtensa', '-M', 'esp32s3', '-m', ENV.fetch('QEMU_PSRAM', '8M'), '-nographic', '-monitor', 'none',
              '-drive', "file=#{dir}/flash.bin,if=mtd,format=raw",
              '-drive', "file=#{dir}/efuse.bin,if=none,format=raw,id=efuse",
              '-global', 'driver=nvram.esp32s3.efuse,property=drive,value=efuse',
              '-global', 'driver=timer.esp32s3.timg,property=wdt_disable,value=true',
              '-serial', "file:#{log}", in: File::NULL, out: File::NULL, err: ENV['QEMU_LOG'] ? :err : File::NULL)
  limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + ENV.fetch('QEMU_LIMIT', '120').to_i
  status = nil
  text = ''
  at_exit { Process.kill(:KILL, pid) rescue nil }
  until status
    sleep 0.2
    text = File.binread(log).force_encoding('UTF-8').scrub.delete("\r")
    status = if text.include?(FINISH) then 0
             elsif text.include?(FAILED) then 1
             elsif text =~ /Guru Meditation|abort\(\) was called|assert failed|Rebooting\.\.\.|stack overflow/
               sleep 1
               text = File.binread(log).force_encoding('UTF-8').scrub.delete("\r").sub(/Rebooting\.\.\..*/m, '')
               2
             elsif Process.clock_gettime(Process::CLOCK_MONOTONIC) > limit then 3
             end
  end
  Process.kill(:KILL, pid)
  Process.wait(pid)
  if status < 2 && !File.exist?(seen)
    File.binwrite(File.join(dir, 'after.bin'), File.binread(File.join(dir, 'flash.bin'), 1 << 20, STORAGE))
    system(littlefs, 'extract', File.join(dir, 'after.bin'), File.join(dir, 'after'), '--block-size=4096', '--name-max=64', out: File::NULL)
    FileUtils.rm_rf([File.join(dir, 'after/home'), File.join(dir, 'after/tmp')])
    File.rename(File.join(dir, 'after'), seen) if File.directory?(File.join(dir, 'after/bin')) && !File.exist?(seen)
  end
  text = text.split("#{START}\n", 2).last if text.include?(START) && !ENV['QEMU_LOG']
  if status == 2 && !text.include?(START) && (tries = ENV['QEMU_TRIES'].to_i) < 3
    # now and then the chip crashes as it starts, before any program: the watchdog goes while core 1 looks at it
    warn 'qemu.rb: crashed before the program began, once more'
    FileUtils.rm_rf(dir)
    exec({ 'QEMU_TRIES' => (tries + 1).to_s }, RbConfig.ruby, __FILE__, *ARGV)
  end
  text = text.sub(/\n(#{FINISH}|#{FAILED}).*/m, '')
  # the console is one for both: what the gem writes about a Ractor that failed goes to the standard error output
  text = text.gsub(/#<Ractor:.* terminated with exception:\n(?:(?:\t| *from |\/home\/program\.rb).*(?:\n|\z))+/) { |m| $stderr.print(m); '' }
  print text
  $stdout.flush
  exit! status
end
