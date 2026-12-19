# frozen_string_literal: true

require "yaml"
require "tempfile"
require_relative "rule"

module Declscope
  module Baseline
    module_function

    def load(path)
      return [] unless path && File.exist?(path)

      document = YAML.safe_load_file(path)
      invalid = "invalid baseline: #{path}"
      raise ArgumentError, invalid unless document.is_a?(Hash) && document.keys == ["packages"]

      keys = []
      pairs = lambda do |map|
        raise ArgumentError, invalid unless map.is_a?(Hash) && map.keys.all?(String)
        map
      end
      pairs.call(document["packages"]).each do |package, rules|
        pairs.call(rules).each do |rule, namespaces|
          pairs.call(namespaces).each do |namespace, names|
            raise ArgumentError, invalid unless names.is_a?(Array) && names.all?(String)

            names.each { |name| keys << [package, rule, namespace, name] }
          end
        end
      end
      keys
    rescue Psych::Exception => e
      raise ArgumentError, "#{path}: #{e.message}"
    end

    def write(targets, packages, merge:, shrink: true)
      documents = targets.to_h do |path, keys|
        if merge
          keys += load(path).reject do |pkg, rule, *|
            packages.include?(pkg) && (shrink || rule != Rule::OVERPUBLIC)
          end
        end
        tree = {}
        keys.uniq.sort.each do |pkg, rule, ns, name|
          rules = tree[pkg] ||= {}
          namespaces = rules[rule] ||= {}
          (namespaces[ns] ||= []) << name
        end
        [path, YAML.dump("packages" => tree)]
      end
      documents.each do |path, yaml|
        Tempfile.create(".baseline", File.dirname(path)) do |file|
          file.write(yaml)
          file.close
          File.rename(file.path, path)
        end
      end
    end
  end
end
