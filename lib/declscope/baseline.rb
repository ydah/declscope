# frozen_string_literal: true

require "set"
require_relative "rule"

module Declscope
  module Baseline
    NONE = Set.new.freeze
    module_function

    # The recorded keys as a set, which stays the same object while the file does.
    def records(path)
      return NONE unless path && File.exist?(path)

      stat = File.stat(path)
      key = [stat.mtime, stat.size, stat.ino]
      @records ||= {}
      return @records[path].last if @records[path]&.first == key && stat.mtime < Time.now - 2

      set = load(path).to_set
      set = @records[path].last if @records[path]&.last == set
      @records[path] = [key, set]
      set
    end

    def load(path)
      return [] unless path && File.exist?(path)

      require "yaml"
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

    # others: the package and namespace of each file outside the run, whose entries stay.
    def write(targets, packages, merge:, others: [], prune: false, shrink: true)
      require "tempfile"
      require "yaml"
      documents = targets.to_h do |path, keys|
        keys &= load(path) if prune
        if merge || prune
          keys += load(path).reject do |pkg, rule, namespace, _|
            packages.include?(pkg) && !others.include?([pkg, namespace]) && (shrink || rule != Rule::OVERPUBLIC)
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
        path = File.realpath(path) if File.exist?(path)
        mode = File.exist?(path) ? File.stat(path).mode & 0o777 : 0o666 & ~File.umask
        Tempfile.create(".baseline", File.dirname(path)) do |file|
          file.write(yaml)
          file.chmod(mode)
          file.close
          File.rename(file.path, path)
        end
      end
    end
  end
end
