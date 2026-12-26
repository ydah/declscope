# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "set"

module Declscope
  # Records cross-file calls of private methods while tests run (T2). Load it from the test helper
  # before the application:
  #
  #   require "declscope/trace"
  #   Declscope::Trace.start(output: "tmp/declscope/trace")
  #
  # Each process writes its own file when it exits. `declscope trace merge DIR` combines them.
  module Trace
    module_function

    def start(output: "tmp/declscope/trace", root: Dir.pwd)
      @root = File.join(File.realpath(root), "")
      @output = File.expand_path(output, root)
      @calls = Set.new
      @hooks = []
      @name = Module.instance_method(:name)
      Module.prepend(Added)
      ObjectSpace.each_object(Module) do |mod|
        (mod.instance_methods(false) + mod.private_instance_methods(false)).each { |m| hook(mod, m) }
      end
      at_exit { stop }
    end

    # Hooks each method defined from now on.
    module Added
      def method_added(name)
        Trace.hook(self, name)
        super
      end

      def singleton_method_added(name)
        Trace.hook(singleton_class, name)
        super
      end
    end

    # Hook one project method. The hook turns itself off at the first call if the method is not private.
    def hook(mod, name)
      return unless @hooks

      method = mod.instance_method(name)
      path = method.source_location&.first
      return unless path&.start_with?(@root)

      info = nil
      trace = TracePoint.new(:call) do |tp|
        info ||= describe(tp.defined_class, tp.method_id) || false
        next tp.disable unless info

        caller = caller_locations(2, 1).first
        from = caller&.absolute_path || caller&.path
        @calls << [from.delete_prefix(@root), caller.lineno, *info.first(3)] if from&.start_with?(@root) && from != path
      end
      trace.enable(target: method)
      @hooks << trace
    rescue ArgumentError, NameError
      nil
    end

    # [owner, name, level, defining path] for a private method defined in the project, or nil.
    def describe(klass, method)
      name = @name
      return unless klass.private_method_defined?(method, false)

      location = klass.instance_method(method).source_location
      return unless location && location[0].start_with?(@root)

      if klass.singleton_class?
        attached = klass.respond_to?(:attached_object) ? klass.attached_object : nil
        owner = attached.is_a?(Module) && name.bind_call(attached)
        level = "singleton"
      else
        owner = name.bind_call(klass)
        level = "instance"
      end
      owner && [owner, method.to_s, level, location[0]]
    end

    def stop
      return unless @hooks

      @hooks.each(&:disable)
      @hooks = nil
      FileUtils.mkdir_p(@output)
      files = @calls.map(&:first).uniq.to_h { |path| [path, Digest::SHA256.file(File.join(@root, path)).hexdigest] }
      File.write(File.join(@output, "trace-#{Process.pid}.json"),
                 JSON.generate("version" => 1, "files" => files, "calls" => @calls.to_a))
    end

    # Combine per-process records into one file. A file recorded with different contents keeps
    # only the calls recorded against its latest contents.
    def merge(dir, output)
      paths = Dir[File.join(dir, "trace-*.json")].sort_by { |path| [File.mtime(path), path] }
      raise Error, "no records of a trace in #{dir}" if paths.empty?

      records = paths.map { |path| Evidence.read(path) }
      files = records.each_with_object({}) { |record, all| all.merge!(record.fetch("files")) }
      calls = records.flat_map do |record|
        record.fetch("calls").select { |path, *| record.fetch("files")[path] == files[path] }
      end.uniq.sort
      FileUtils.mkdir_p(File.dirname(output))
      File.write(output, JSON.generate("version" => 1, "files" => files, "calls" => calls))
      calls.size
    end
  end
end
