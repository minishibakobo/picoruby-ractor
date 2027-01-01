# R2P2 for the Pico 2 (W) with Ractors: PicoRuby's own build config, and these gems. rp2350/firmware.rb uses it.
#   PICORB_BOARD   pico2_w or pico2
#   PICORUBY_RACT  a checkout of picoruby-ract, to have `go { }` too
#   RACTOR_CHECK   1: with the gem that the check needs
board = ENV.fetch('PICORB_BOARD', 'pico2_w')
name = "r2p2-picoruby-#{board}"
load "#{MRUBY_ROOT}/build_config/#{name}.rb"

MRuby::CrossBuild.new(name) do |conf|
  conf.gem gemdir: File.expand_path('../gems/picoruby-ractor', __dir__)
  conf.gem gemdir: File.expand_path(ENV['PICORUBY_RACT']) if ENV['PICORUBY_RACT']
  conf.gem gemdir: File.expand_path('check', __dir__) if ENV['RACTOR_CHECK'] == '1'
end
