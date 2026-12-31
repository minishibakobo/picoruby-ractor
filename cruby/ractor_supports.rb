# Ractor.supports? for CRuby, which does not have it: a program that asks runs on both.
#
#   require_relative 'ractor_supports' if RUBY_ENGINE == 'ruby'
#
# The names are those of the gems of PicoRuby, without picoruby- or mruby-, and a few more. Here are the ones that
# CRuby has, in its core or its standard library; all of them work in a Ractor of CRuby 4.1 (cruby/capabilities.rb).
class Ractor
  SUPPORTED_FEATURES = %i[
    base64 benchmark binding data dir encoding enumerator env errno eval fiber file frozen_sharing io io_console json
    logger marshal math method objectspace openssl pack parallel process random regexp set signal socket strscan struct
    thread time uri yaml zlib
  ].freeze

  def self.supports?(feature)
    raise TypeError, "#{feature.inspect} is not a symbol" unless feature.is_a?(Symbol)

    SUPPORTED_FEATURES.include?(feature)
  end
end
