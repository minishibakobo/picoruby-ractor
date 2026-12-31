# The list of what an ESP32-S3 can do.
#
#   MRUBY_CONFIG=.../build_config/targets/esp32.rb rake ractor:capabilities
#
# For the list only; no ESP-IDF is needed, and this does not make a firmware. The gems and the macros that decide
# something are those of R2P2-ESP32 bdb575a, components/picoruby-esp32/build_config/xtensa-esp-picoruby.rb.
MRuby::CrossBuild.new('esp32') do |conf|
  gems = File.expand_path('../../gems', __dir__)
  mruby_gems = "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/mrbgems"

  conf.toolchain('gcc')
  conf.cc.defines << 'PICORB_PLATFORM_ESP32' << 'MRB_TICK_UNIT=10' << 'MRB_TIMESLICE_TICK_COUNT=1' << 'MRB_UTF8_STRING'
  conf.cc.defines << 'MRB_INT32' << 'MRB_WORD_BOXING' << 'MRB_32BIT' << 'PICORB_ALLOC_ESTALLOC' << 'PICORB_ALLOC_ALIGN=8'
  conf.picoruby

  conf.gem gemdir: "#{mruby_gems}/mruby-bigint"
  conf.gembox 'minimum'
  conf.gembox 'core'
  %w[kernel-ext string-ext array-ext objectspace metaprog error sprintf math].each do |gem|
    conf.gem gemdir: "#{mruby_gems}/mruby-#{gem}"
  end
  %w[esp32 shell picoline vim rng base64 yaml gpio i2c spi adc uart pwm irq rmt pulse_counter mbedtls socket network
     net-mqtt net-ntp adafruit_sk6812].each { |gem| conf.gem core: "picoruby-#{gem}" }

  conf.gem(gemdir: "#{gems}/picoruby-ractor") { |g| g.ractor vms: 1 }
end
