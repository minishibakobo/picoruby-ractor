# For the build config:  conf.gem(core: 'picoruby-socket', &RACTOR_SOCKET)
#
# picoruby-socket needs OpenSSL, for SSLSocket: this finds it. The gem itself is built as it is.
RACTOR_SOCKET = lambda do |spec|
  # the picoruby command is linked with the options of the build alone, not with those of its gems
  linker = spec.build.linker
  linker.libraries << 'ssl' << 'crypto'
  if (openssl = RACTOR_OPENSSL.call)
    spec.cc.include_paths << "#{openssl}/include"
    linker.library_paths << "#{openssl}/lib"
  end
end

# The directory of OpenSSL, where the compiler does not find it by itself: OPENSSL_DIR, or on a Mac the one of Homebrew,
# which keeps it apart from the library of the system.
RACTOR_OPENSSL = lambda do
  dir = ENV['OPENSSL_DIR']
  if dir.nil?
    next unless RUBY_PLATFORM.include?('darwin')

    begin
      dir = IO.popen(%w[brew --prefix openssl], err: File::NULL, &:read).strip
    rescue Errno::ENOENT
      dir = '' # no Homebrew
    end
  end
  next dir if File.exist?("#{dir}/include/openssl/ssl.h")

  raise "picoruby-socket needs OpenSSL, and #{dir.empty? ? 'it was not found' : "#{dir} does not have it"}. " \
        'Install it (on a Mac: brew install openssl), or set OPENSSL_DIR to the directory with its include/ and lib/.'
end
