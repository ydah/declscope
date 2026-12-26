# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "open3"
require "timeout"

module Declscope
  # Loads the application in a child process and records its runtime structure (T1).
  module Snapshot
    PROBE = File.expand_path("snapshot/probe.rb", __dir__)

    module_function

    def requires(root, settings)
      configured = settings.fetch("require")
      return configured unless configured.empty?
      return ["config/environment.rb"] if File.file?(File.join(root, "config/environment.rb"))

      raise ArgumentError, "snapshot.require is empty and config/environment.rb does not exist"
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
      data.fetch("modules").size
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
          Process.kill("KILL", thread.pid)
          raise Error, "snapshot timed out after #{timeout} seconds"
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
