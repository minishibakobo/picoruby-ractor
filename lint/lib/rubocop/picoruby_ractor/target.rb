require 'digest'
require 'json'

module RuboCop
  module PicoRubyRactor
    # One environment: the list that its build wrote, and what the policy says of it.
    class Target
      SHIPPED = File.expand_path('../../../capabilities', __dir__)
      SCHEMA = 1

      attr_reader :name, :levels, :digest

      # entry: 'linux', 'build/linux/ractor_capabilities.json', or { 'list' => one of them, 'levels' => {} }
      def self.load(entry, dir)
        entry = { 'list' => entry } unless entry.is_a?(Hash)
        shipped = "#{SHIPPED}/#{entry['list']}.json"
        path = File.file?(shipped) ? shipped : File.expand_path(entry['list'].to_s, dir)
        unless File.file?(path)
          names = Dir["#{SHIPPED}/*.json"].map { |f| File.basename(f, '.json') }.sort
          raise ValidationError, "Ractor/Targets: there is no list named #{entry['list']}. Use one of #{names.join(', ')}, " \
                                 'or the path of a ractor_capabilities.json that a build wrote.'
        end
        text = File.read(path)
        new(JSON.parse(text), entry['levels'] || {}, Digest::SHA256.hexdigest(text), path)
      end

      def self.shipped = @shipped ||= Dir["#{SHIPPED}/*.json"].sort.map { |f| load(File.basename(f, '.json'), nil) }

      # The constants that some environment has: one that is in none may be the program's own
      def self.known_constants = @known_constants ||= shipped.flat_map { |t| t.constants.to_a }.to_set

      def self.known_features = @known_features ||= shipped.flat_map { |t| t.features.keys }.to_set

      def initialize(list, levels, digest, path)
        unless list['schema'] == SCHEMA
          raise ValidationError, "Ractor/Targets: this lint cannot read the format of #{path} (schema #{list['schema'].inspect})"
        end

        @list, @levels, @digest = list, levels, digest
        @name = list['target']
        @constants = list['constants'].to_set
      end

      attr_reader :constants

      def engine = @list['engine']
      def features = @list['features']
      def supports?(feature) = features.fetch(feature.to_s, false)

      # :ok, :raise, :differ or :stall; an older list does not know a newer behaviour
      def outcome(behaviour) = @list['behaviours'].fetch(behaviour.to_s, 'ok').to_sym

      def own_global?(name) = @list['own_globals'].include?(name)
      def raises?(path, method) = @list['raises'].fetch(path, []).include?(method.to_s)
      def kernel_raises?(method) = @list['kernel_raises'].include?(method.to_s)
      def missing?(path) = @list['closed'] && !@constants.include?(path)
      def ractor_kb = @list['ractor_kb']
    end
  end
end
