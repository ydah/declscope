# frozen_string_literal: true

# Loaded before YAML, it keeps RubyGems from searching every installed gem for it.
require "stringio"
require_relative "rule"
require_relative "namespace"
require_relative "scope"
require_relative "config/filter"

module Declscope
  class Config
    DEFAULTS = {
      "defaults" => %w[private_methods instance_variables private_constants].to_h { |key| [key, "private"] },
      "rules" => {
        Rule::BOUNDARY => "on", Rule::SURPLUS => "strict", Rule::UNUSED => "strict",
        "scopes" => { "max_names" => 3, "fix_scope" => "narrowest" },
        "naming" => { Rule::QUALIFY => "never", "public" => false, "mixins" => false,
                      "fix" => false, "vocabulary" => {} }
      },
      "filter" => { "only" => [], "omit" => [] },
      "tests" => { "patterns" => %w[**/*_test.rb **/*_spec.rb test_*.rb **/{test,tests,spec}/**/test_*.rb],
                   "roots" => { "spec" => %w[app lib .], "test" => %w[app lib .] } },
      "uses" => { "callbacks" => [], "blocks" => [] },
      "packs" => { "enable" => [], "disable" => [] },
      "snapshot" => { "require" => [], "eager_load" => true, "timeout" => 300 },
      "internal" => [],
      "baseline" => nil,
      "compat" => "none"
    }.freeze

    attr_reader :settings, :filters, :paths

    def initialize(settings = DEFAULTS, filters = [], paths = [])
      @settings, @filters, @paths = settings, filters, paths
    end

    def load(file)
      # Loading it takes half of a run without configuration.
      require "yaml"
      text = File.read(file, encoding: Encoding::UTF_8)
      layer = YAML.safe_load(text, fallback: {})
      distinct(YAML.parse(text) || [])
      dir = File.dirname(file)
      validate(layer, DEFAULTS, "")
      layer["baseline"] = File.expand_path(layer["baseline"], dir) if layer["baseline"]
      layer["internal"]&.map! { |path| File.expand_path(path, dir) }
      chain = filters
      chain += [Filter.new(dir, layer["filter"])] if layer["filter"]
      merged = merge_sections(settings, layer)
      wide = merged["defaults"].values.find { |scope| !Scope.parse(scope).classic? } if merged["compat"] == "declscope"
      raise ArgumentError, "defaults: #{wide} is not available with compat: declscope" if wide

      Config.new(merged, chain, paths + [file])
    rescue Psych::Exception, ArgumentError => e
      raise ArgumentError, "#{file}: #{e.message}"
    end

    private

    def merge_sections(parent, layer)
      parent.merge(layer) do |key, old, value|
        value.is_a?(Hash) && key != "roots" ? merge_sections(old, value) : value
      end
    end

    # YAML would take the last of equal keys and drop the others.
    def distinct(nodes)
      nodes.grep(Psych::Nodes::Mapping).each do |mapping|
        keys = mapping.children.each_slice(2).map(&:first).grep(Psych::Nodes::Scalar)
        keys.group_by(&:value).each_value do |first, again|
          raise ArgumentError, "the key #{first.value} is on line #{first.start_line + 1} and again on line #{again.start_line + 1}" if again
        end
      end
    end

    def validate(section, defaults, prefix)
      keys = defaults.keys.join(", ")
      name = "#{prefix.chomp(".")}: " unless prefix.empty?
      raise ArgumentError, "#{name}expected a mapping with keys #{keys}" unless section.is_a?(Hash)

      section.each do |key, value|
        path = "#{prefix}#{key}"
        raise ArgumentError, "unknown key #{path} (allowed keys: #{keys})#{Declscope.suggest(key.to_s, defaults.keys)}" unless defaults.key?(key)

        default = defaults[key]
        case default
        when Hash
          if %w[vocabulary roots].include?(key)
            section[key] = mapping(value, path, key == "vocabulary")
          else
            validate(value, default, "#{path}.")
          end
        when Array
          strings(value, path)
        when true, false
          raise ArgumentError, "expected true or false for #{path}" unless [true, false].include?(value)
        when Integer
          raise ArgumentError, "expected a non-negative integer for #{path}" unless value.is_a?(Integer) && value >= 0
        when String
          section[key] = mode(key, value, path)
        when nil
          raise ArgumentError, "expected a path for #{path}" unless nonempty_string?(value)
        end
      end
    end

    def mode(key, value, path)
      return default(value, path) unless (modes = Rule::MODES[key])

      value = { true => "on", false => "off" }.fetch(value, value) if modes.include?("off")
      return value if modes.include?(value)

      raise ArgumentError, "#{path}: invalid value #{value.inspect} (want one of #{modes.join(', ')})"
    end

    # A default cannot name files, which differ from one declaration to the next.
    def default(value, path)
      scope = begin
        Scope.parse(value) if value.is_a?(String)
      rescue ArgumentError
        nil
      end
      return scope.to_s if scope&.names&.empty?

      raise ArgumentError, "#{path}: invalid value #{value.inspect} (want private, shared or shared(...) with any of #{Scope::RELATIONS.join(', ')})"
    end

    def nonempty_string?(value)
      value.is_a?(String) && !value.empty?
    end

    def strings(value, path)
      return if value.is_a?(Array) && value.all? { |s| nonempty_string?(s) }

      raise ArgumentError, "#{path} must be a list of non-empty strings"
    end

    def mapping(value, path, vocabulary)
      raise ArgumentError, "#{path} must be a mapping" unless value.is_a?(Hash)

      value.each_with_object({}) do |(key, words), result|
        raise ArgumentError, "#{path}: invalid key #{key.inspect}" unless nonempty_string?(key)

        if vocabulary
          next if words.nil? || words == []
          key = Namespace.normalize(key)
          raise ArgumentError, "#{path}: duplicate namespace #{key.inspect}" if result.key?(key)
        end
        strings(words, "#{path}.#{key}")
        result[key] = words
      end
    end
  end
end
