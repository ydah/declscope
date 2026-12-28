# frozen_string_literal: true

require "digest"
require "json"
require "set"

module Declscope
  # Runtime evidence that refines the syntax-only index: T1 structure from `declscope snapshot`
  # and T2 calls recorded by `declscope/trace` during tests. Records keep file digests, and a
  # record about a file that changed since is ignored.
  class Evidence
    SNAPSHOT = "tmp/declscope/snapshot.json"
    TRACE = "tmp/declscope/trace.json"

    attr_reader :snapshot, :trace

    def self.load(root)
      snapshot = read(File.join(root, SNAPSHOT), "modules" => Hash)
      trace = read(File.join(root, TRACE), "calls" => Array)
      new(snapshot, trace) if snapshot || trace
    end

    # shape: what the record holds besides the digests of files.
    def self.read(path, shape)
      @read ||= {}
      return unless File.file?(path)

      key = [path, File.mtime(path), File.size(path)]
      @read[key] ||= JSON.parse(File.read(path)).tap do |record|
        valid = record.is_a?(Hash) && record["version"] == 1 && { "files" => Hash, **shape }.all? { |key, type| record[key].is_a?(type) }
        raise Error, "#{path}: not a record that this version of declscope reads, so record it again" unless valid
      end
    rescue JSON::ParserError => e
      raise Error, "#{path}: #{e.message}"
    end

    def initialize(snapshot, trace)
      @snapshot = snapshot
      @trace = trace
    end

    # Bind the evidence to the sources being analyzed. Returns self.
    # stale: paths to treat as changed since the recording.
    def bind(sources, stale: @stale || [])
      @stale = stale
      @sources = sources.to_h { |file| [file.path, file] }
      @digests = Hash.new { |h, path| h[path] = (file = @sources[path]) && Digest::SHA256.hexdigest(file.content) }
      stale.each { |path| @digests[path] = :stale }
      self
    end

    def fresh_file?(record, path) = record.fetch("files", {})[path] == @digests[path]

    # Modules whose runtime structure still describes the code: no file that defines them or one
    # of their recorded ancestors changed.
    def fresh_modules(module_files)
      return {} unless snapshot

      modules = snapshot.fetch("modules")
      unchanged = modules.select do |name, data|
        next unless module_files.key?(name)

        files = module_files[name] + data.fetch("methods").values.filter_map { |m| m[1] }
        files.uniq.all? { |path| fresh_file?(snapshot, path) }
      end
      unchanged.select do |_, data|
        (data.fetch("ancestors") + data.fetch("singleton").map(&:first)).all? do |ancestor|
          !modules.key?(ancestor) || unchanged.key?(ancestor)
        end
      end
    end

    # Method names every module defines, gems included, for rename checks.
    def defined_names(owner)
      return Set.new unless snapshot

      @names ||= {}
      @names[owner] ||= begin
        data = snapshot.fetch("modules")[owner] || {}
        chain = data.fetch("ancestors", []) + data.fetch("singleton", []).map(&:first)
        chain.flat_map do |name|
          own = snapshot.fetch("modules")[name]
          own ? own.fetch("methods").keys.map { |key| key.split(" ", 2).last } : snapshot.fetch("others", {}).fetch(name, [])
        end.to_set
      end
    end

    # Calls observed in tests whose caller file is unchanged: [path, line, owner, name, level].
    def calls
      return [] unless trace

      trace.fetch("calls").select { |path, *| @sources.key?(path) && fresh_file?(trace, path) }
    end
  end
end
