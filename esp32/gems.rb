# The Ractor gems for a build config of R2P2-ESP32: README.md has the line that reads this inside its block.
# picoruby-ractor: PICORUBY_RACTOR is where its repository is
if (ractor = ENV['PICORUBY_RACTOR'])
  conf.gem gemdir: "#{ractor}/gems/picoruby-ractor"
  if ENV['RACTOR_TESTS']
    %w[sharing active-object pipeline].each { |name| conf.gem gemdir: "#{ractor}/gems/picoruby-ractor-#{name}" }
    %w[mruby-binding mruby-proc-ext mruby-method mruby-eval mruby-struct mruby-object-ext mruby-hash-ext mruby-numeric-ext
       mruby-toplevel-ext mruby-fiber mruby-enum-ext mruby-enumerator mruby-data mruby-task-thread].each do |name|
      conf.gem gemdir: "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/mrbgems/#{name}"
    end
    conf.gem core: 'picoruby-regexp'
    conf.gem core: 'picoruby-json'
    conf.gem github: 'minishibakobo/picoruby-msgpack', checksum_hash: 'c83458264a9d92ca70fd0a51d02e77c1435b874c'
    conf.gem core: 'picoruby-picotest'
  end
end
