# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "declscope/workspace"
require "declscope/server"
require "json"

class WorkspaceTest < Minitest::Test
  CLASSES = %w[Base Child Other Mixin].freeze

  def random_file(rng, name)
    klass = name.capitalize
    lines = []
    lines << "# declscope:shared(descendants)" if rng.rand < 0.2
    header = case rng.rand(3)
             when 0 then "class #{klass} < #{CLASSES.sample(random: rng)}"
             when 1 then "module #{klass}"
             else "class #{klass}"
             end
    lines << header
    lines << "  include Mixin" if rng.rand < 0.3 && klass != "Mixin"
    rng.rand(1..3).times do |i|
      lines << "  # declscope:shared" if rng.rand < 0.15
      lines << "  private def m#{rng.rand(4)}_#{i} = #{%w[m0_0 m1_1 m2_0 m3_2 @v].sample(random: rng)}"
    end
    lines << "  def run = @v = m#{rng.rand(4)}_0" if rng.rand < 0.5
    lines << "end"
    lines.join("\n") + "\n"
  end

  def test_incremental_results_equal_a_full_analysis
    rng = Random.new(7)
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      names = %w[base child other mixin extra]
      names.each { |name| File.write(File.join(root, "#{name}.rb"), random_file(rng, name)) }
      workspace = Declscope::Workspace.new(root:)
      seen = 0
      40.times do |step|
        name = names.sample(random: rng)
        path = File.join(root, "#{name}.rb")
        case rng.rand(4)
        when 0 then File.delete(path) if File.exist?(path)
        when 1 then workspace.open("#{name}.rb", random_file(rng, name))
        when 2 then workspace.close("#{name}.rb")
        else
          File.write(path, random_file(rng, name))
          File.utime(Time.now - 100 - step, Time.now - 100 - step, path) if rng.rand < 0.5
        end
        overlay = workspace.instance_variable_get(:@overlay)
        full = Declscope::Analysis.new(Declscope::Project.new(root:, overlay:), fixes: :directives)
        full.verify
        incremental = workspace.analysis
        seen += incremental.diagnostics.size
        assert_equal full.diagnostics.map(&:as_json), incremental.diagnostics.map(&:as_json), "step #{step}"
        assert_equal full.diagnostics.map { |d| d.edits.map(&:text) }, incremental.diagnostics.map { |d| d.edits.map(&:text) }
      end
      assert_operator seen, :>, 40
    end
  end
end

class ServerTest < Minitest::Test
  EXE = File.expand_path("../exe/declscope", __dir__)

  def test_cli_forwards_to_a_running_server
    require "open3"
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      File.write(File.join(root, "Gemfile"), "")
      File.write(File.join(root, "a.rb"), "class A\n  private def work = 1\nend\n")
      File.write(File.join(root, "b.rb"), "class B < A; def run = work; end\n")
      env = { "DECLSCOPE_SERVER" => nil }
      reader, writer = IO.pipe
      pid = spawn(env, RbConfig.ruby, EXE, "server", chdir: root, err: writer)
      writer.close
      assert_match(/serving/, reader.gets)
      begin
        out, _, status = Open3.capture3(env, RbConfig.ruby, EXE, "--format", "json", chdir: root)
        assert_equal 3, status.exitstatus
        assert_equal "A#work", JSON.parse(out).dig("findings", 0, "declaration").split.last
        File.write(File.join(root, "b.rb"), "class B; end\n")
        _, _, status = Open3.capture3(env, RbConfig.ruby, EXE, chdir: root)
        assert_equal 0, status.exitstatus
        socket = Declscope::Server.socket_path(root)
        assert File.socket?(socket)
        response = UNIXSocket.open(socket) { |s| s.puts("{}"); JSON.parse(s.gets) }
        assert response["error"]
      ensure
        Process.kill("TERM", pid)
        Process.wait(pid)
      end
      refute File.exist?(Declscope::Server.socket_path(root))
    end
  end
end
