# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "set"
require_relative "client"

module Declscope
  # Records cross-file calls of private methods while tests run (T2). Load it from the test helper
  # before the application:
  #
  #   require "declscope/trace"
  #   Declscope::Trace.start(output: "tmp/declscope/trace")
  #
  # Each process writes its own file when it exits. `declscope trace merge DIR` combines them.
  module Trace
    # Classes may have methods of their own by these names.
    OWN = %i[name singleton_class? instance_method instance_methods private_instance_methods private_method_defined?]
          .to_h { |name| [name, Module.instance_method(name)] }.freeze
    private_constant :OWN

    module_function

    def ask(mod, name, *args) = OWN.fetch(name).bind_call(mod, *args)

    def start(output: "tmp/declscope/trace", root: Client.root)
      return if @hooks

      @root = File.join(File.realpath(root), "")
      @output = File.expand_path(output, root)
      @calls = Set.new
      @hooks = []
      Module.prepend(Added)
      ObjectSpace.each_object(Module) do |mod|
        %i[instance_methods private_instance_methods].each { |kind| ask(mod, kind, false).each { |m| hook(mod, m) } }
      end
      # Test frameworks run the tests in at_exit, perhaps after a block given here. Finalizers come last.
      ObjectSpace.define_finalizer(Added, proc { stop })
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

      method = ask(mod, :instance_method, name)
      path = method.source_location&.first
      return unless path&.start_with?(@root)

      # The two copies that module_function makes share one trace, and only one of them is private.
      copies = {}.compare_by_identity
      trace = TracePoint.new(:call) do |tp|
        copy = tp.defined_class
        info = copies.fetch(copy) { copies[copy] = describe(copy, tp.method_id) }
        next (tp.disable if copy.equal?(mod)) unless info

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
      return unless ask(klass, :private_method_defined?, method, false)

      location = ask(klass, :instance_method, method).source_location
      return unless location && location[0].start_with?(@root)

      if ask(klass, :singleton_class?)
        attached = klass.respond_to?(:attached_object) ? klass.attached_object : nil
        owner = Module === attached && ask(attached, :name)
        level = "singleton"
      else
        owner = ask(klass, :name)
        level = "instance"
      end
      owner && [owner, method.to_s, level, location[0]]
    end

    def stop
      return unless @hooks

      @hooks.each(&:disable)
      @hooks = nil
      FileUtils.mkdir_p(@output)
      # A test may have deleted a file that it wrote.
      found = @calls.map(&:first).uniq.select { |path| File.file?(File.join(@root, path)) }
      files = found.to_h { |path| [path, Digest::SHA256.file(File.join(@root, path)).hexdigest] }
      File.write(File.join(@output, "trace-#{Process.pid}.json"),
                 JSON.generate("version" => 1, "files" => files, "calls" => @calls.select { |path, *| files.key?(path) }))
    end

    # Combine per-process records into one file. A file recorded with different contents keeps
    # only the calls recorded against its latest contents.
    def merge(dir, output)
      paths = Dir[File.join(dir, "trace-*.json")].sort_by { |path| [File.mtime(path), path] }
      raise Error, "no records of a trace in #{dir}: call Declscope::Trace.start in the test helper and run the tests" if paths.empty?

      records = paths.map { |path| Evidence.read(path, "calls" => Array) }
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
