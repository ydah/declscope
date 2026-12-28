# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "open3"
require "set"
require "timeout"

module Declscope
  # Loads the application in a child process and records its runtime structure (T1).
  module Snapshot
    PROBE = File.expand_path("snapshot/probe.rb", __dir__)

    module_function

    def requires(root, settings)
      configured = settings.fetch("require")
      return configured unless configured.empty?

      gems = Dir.children(root).sort.grep(/\.gemspec\z/) { |name| "lib/#{name.delete_suffix(".gemspec")}.rb" }
      main = ["config/environment.rb", *gems.flat_map { |path| [path, path.tr("-", "/")] }]
             .find { |path| File.file?(File.join(root, path)) }
      return [main] if main

      raise ArgumentError, "found neither config/environment.rb nor the main file of a gem; " \
                           "list what loads the code under snapshot.require, such as lib/shop.rb"
    end

    def run(project, output: File.join(project.root, Evidence::SNAPSHOT))
      settings = (project.sources.first&.config || Config::DEFAULTS).fetch("snapshot")
      index = Index.new(project.sources, excluded: project.excluded)
      input = { root: project.root, require: requires(project.root, settings),
                eager_load: settings.fetch("eager_load"), modules: index.modules }
      env = { "RAILS_ENV" => ENV.fetch("RAILS_ENV", "test") }
      data = capture(env, input, settings.fetch("timeout"), project.root)
      raise Error, "snapshot failed: #{data}" unless data.is_a?(Hash)

      files = project.sources.to_h { |file| [file.path, Digest::SHA256.hexdigest(file.content)] }
      FileUtils.mkdir_p(File.dirname(output))
      File.write(output, JSON.generate({ "version" => 1, "files" => files }.merge(data)))
      [data.fetch("modules").size, unloaded(project, index, data.fetch("modules")).size]
    end

    # The modules that the source outside tests defines and a snapshot lacks, with a file of each.
    def unloaded(project, index, recorded)
      tests = project.sources.select(&:testing?).to_set(&:path)
      files = index.module_files
      (index.modules - recorded.keys).sort.filter_map do |name|
        path = files[name].find { |file| !tests.include?(file) }
        [name, path] if path
      end
    end

    # What the probe answers, or a text that says why there is no answer.
    def capture(env, input, timeout, root)
      Open3.popen3(env, RbConfig.ruby, PROBE, chdir: root) do |stdin, stdout, stderr, thread|
        printed = +""
        reader = Thread.new { stdout.binmode.read }
        printer = Thread.new { loop { printed << stderr.readpartial(4096) } }
        [reader, printer].each { |reading| reading.report_on_exception = false }
        begin
          stdin.binmode.write(Marshal.dump(input))
          stdin.close
        rescue Errno::EPIPE
          # It ended before it read anything, and has printed why.
        end
        unless thread.join(timeout)
          begin
            Process.kill("KILL", thread.pid)
            raise Error, "snapshot timed out after #{timeout} seconds"
          rescue Errno::ESRCH
            # It ended in the meantime and has answered.
          end
        end
        answer = reader.value
        next Marshal.load(answer) unless answer.empty?

        # A process that the application left running may keep the stream open.
        printer.join(1) rescue EOFError
        "#{thread.value}\n#{printed.lines.last(5).join}"
      end
    end
  end
end
