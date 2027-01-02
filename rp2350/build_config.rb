# R2P2 for the Pico 2 (W) with Ractors: PicoRuby's own build config, and these gems. rp2350/firmware.rb uses it.
#   PICORB_BOARD   pico2_w or pico2
#   PICORUBY_RACT  a checkout of picoruby-ract, to have `go { }` too
#   RACTOR_CHECK   1: with the gem that the check needs
#   RACTOR_LEAVE_OUT  the gems of PicoRuby's config to leave out, with spaces between them; empty: none
board = ENV.fetch('PICORB_BOARD', 'pico2_w')
name = "r2p2-picoruby-#{board}"
load "#{MRUBY_ROOT}/build_config/#{name}.rb"

# With all gems of PicoRuby's config, the main VM takes 278 of the 394 KB before a program runs, and the VM of the
# Ractors about 100: what is left is too little. These are for sound, MIDI, keyboards, Bluetooth,
# screens, HTTP, MQTT and the like. Ract takes about 100 KB more, so the network goes too where it comes in.
WITH_RACT = %w[drb net-websocket net-ntp network socket mbedtls cyw43 marshal yaml dfu picomodem].freeze
LEAVE_OUT = ENV.fetch('RACTOR_LEAVE_OUT', [*%w[
  midibase midibase-looper midibase-mml psg uart-midi usb-cdc-midi keyboard keyboard_matrix usb-hid ble ble-uart
  shinonome bdffont karmatic_arcade terminus rapicco vim vram benchmark logger jwt net-mqtt net-http uri
], *(WITH_RACT if ENV['PICORUBY_RACT'])].join(' ')).split.map { |gem| "picoruby-#{gem}" }

MRuby::CrossBuild.new(name) do |conf|
  conf.cc.defines << 'RACTOR_ERRNO_ALL' if ENV['RACTOR_ERRNO'] == 'all' # closed in the Ractors, for about 30 KB of RAM
  conf.gems.reject! { |gem| LEAVE_OUT.include?(gem.name) }
  conf.gem gemdir: File.expand_path('../gems/picoruby-ractor', __dir__) do |g|
    # Ract uses these inside Ractors; picoruby-ract brings them
    g.ractor gems: %w[mruby-binding mruby-proc-binding mruby-objectspace-finalizer mruby-objectspace-weakmap] if ENV['PICORUBY_RACT']
  end
  conf.gem gemdir: File.expand_path(ENV['PICORUBY_RACT']) if ENV['PICORUBY_RACT']
  conf.gem gemdir: File.expand_path('check', __dir__) if ENV['RACTOR_CHECK'] == '1'
end
