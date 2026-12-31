require 'rubocop'
require_relative 'rubocop/picoruby_ractor/target'
require_relative 'rubocop/picoruby_ractor/program'
require_relative 'rubocop/picoruby_ractor/plugin'
require_relative 'rubocop/cop/ractor/base'
%w[global_variable unshareable_constant unavailable uncopyable frozen_identity late_class_change class_change
   use_after_move wait_for_itself wait_in_c_block many_ractors unknown_feature].each { |cop| require_relative "rubocop/cop/ractor/#{cop}" }
