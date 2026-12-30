# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "prism"

begin
  require "mcp"
rescue LoadError
  warn "skipping MCP tests: the mcp gem is not installed"
  return
end

class MCPTest < Minitest::Test
  EXE = File.expand_path("../exe/declscope", __dir__)

  def test_what_a_client_learns_of_the_tools
    require "declscope/mcp_server"
    tools = Declscope::MCPServer.tools(Declscope::Workspace.new(root: __dir__)).map { |tool| JSON.parse(JSON.generate(tool.to_h)) }
    hints = { "readOnlyHint" => true, "destructiveHint" => false, "idempotentHint" => true }
    assert_equal [hints], tools.map { |tool| tool["annotations"].slice(*hints.keys) }.uniq
    schemas = tools.to_h { |tool| [tool["name"], tool["inputSchema"]] }
    assert_equal [%w[from], %w[files], %w[path]], schemas.values_at("can_use", "check", "contract").map { |schema| schema["required"] }
    assert_equal 1, schemas.dig("check", "properties", "files", "minItems")
  end

  def test_tools_through_the_sdk_client
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      File.write(File.join(root, "Gemfile"), "")
      File.write(File.join(root, "a.rb"), "class A\n  private def work = 1\nend\n")
      File.write(File.join(root, "b.rb"), "class B < A; def run = work; end\n")
      File.write(File.join(root, "c.rb"), "class C; end\n")
      transport = MCP::Client::Stdio.new(command: RbConfig.ruby, args: [EXE, "mcp", "--root", root],
                                         inherit_env: true, read_timeout: 60)
      client = MCP::Client.new(transport:)
      client.connect
      assert_equal %w[can_use check contract scope_of uses_of], client.tools.map(&:name).sort
      call = lambda do |name, arguments|
        result = client.call_tool(name:, arguments:)
        JSON.parse(result.dig("result", "content", 0, "text"))
      end
      scope = call.call("scope_of", { path: "a.rb", line: 2 })
      assert_equal ["private", "shared(descendants)"], scope.values_at("scope", "needs")
      assert_equal [["descendants", false]], scope["uses"].map { |u| u.values_at("relation", "admitted") }
      assert_equal "b.rb:1:24", call.call("uses_of", { path: "a.rb", line: 2 }).dig("uses", 0, "location")
      assert_equal scope, call.call("scope_of", { declaration: "A#work" })
      can = call.call("can_use", { path: "a.rb", line: 2, from: "c.rb" })
      assert_equal [false, "# declscope:shared(descendants, c)"], can.values_at("allowed", "directive")
      assert_equal "# declscope:shared(descendants, new)", call.call("can_use", { path: "a.rb", line: 2, from: "new.rb" })["directive"]
      assert_equal "# declscope:shared(descendants, further/new)", call.call("can_use", { path: "a.rb", line: 2, from: "further/new.rb" })["directive"]
      # A file that exists but is generated is no source, whatever would be in it.
      File.write(File.join(root, "made.rb"), "# DO NOT EDIT\n")
      made = client.call_tool(name: "can_use", arguments: { path: "a.rb", line: 2, from: "made.rb" })["result"]
      assert_equal [true, "made.rb is not a source of this project"], [made["isError"], made.dig("content", 0, "text")]
      File.delete(File.join(root, "made.rb"))
      [{}, { line: 2 }, { path: "a.rb" }].each do |arguments|
        assert_equal "give a path and line, or a declaration", client.call_tool(name: "scope_of", arguments:).dig("result", "content", 0, "text")
      end
      check = call.call("check", { files: ["b.rb"] })
      assert_equal ["boundary"], check["findings"].map { |d| d["rule"] }
      assert_includes check["proposedDiff"], "+  # declscope:shared(descendants)"
      refute check["findings"].first.key?("moreUses")
      File.write(File.join(root, "b.rb"), "class B < A\n  def run = [#{(["work"] * 30).join(", ")}]\nend\n")
      refute check.key?("unused")
      File.write(File.join(root, "Gemfile.lock"), "GEM\n  specs:\n    prism (#{Prism::VERSION})\n")
      File.write(File.join(root, "c.rb"), "class Quince\n  private def spare = 1\nend\n")
      unused = ->(file) { call.call("check", { files: [file] }).values_at("unused", "moreUnused") }
      assert_equal [[["c.rb:2:15: nothing refers to private method Quince#spare"], nil], [nil, nil]], [unused.call("c.rb"), unused.call("b.rb")]
      File.write(File.join(root, "c.rb"), "class Quince\n  private\n\n#{(1..23).map { |i| "  def spare#{i} = 1\n" }.join}end\n")
      assert_equal([20, 3], unused.call("c.rb").then { |some, more| [some.size, more] })
      File.write(File.join(root, "c.rb"), "class C; end\n")
      brief = ->(file) { call.call("check", { files: [file] })["findings"].first.then { |d| [d["related"].size, d["moreUses"]] } }
      assert_equal [[20, 10], [1, 29]], [brief.call("b.rb"), brief.call("a.rb")]
      names = ->(files) { call.call("check", { files: }).then { |d| [d["findings"].size, d["notChecked"]] } }
      Dir.mktmpdir do |other|
        File.symlink(root, link = File.join(other, "link"))
        assert_equal [[1, nil]] * 2, [names.call([File.join(link, "b.rb")]), names.call([link])]
        assert_equal "a.rb:2:15", call.call("scope_of", { path: File.join(link, "a.rb"), line: 2 })["location"]
      end
      assert_equal [[1, nil], [0, nil], [1, %w[nope.rb notes.txt]]], [names.call(["."]), names.call(["c.rb"]), names.call(%w[nope.rb b.rb notes.txt])]
      assert_includes call.call("contract", { path: "a.rb" })["summary"], "A#work  private, used from b, crossing"
      assert_equal "class A\n  private def work = 1\nend\n", File.read(File.join(root, "a.rb"))
      File.write(File.join(root, "a.rb"), "class A\n  private def work = 1\n  def run = [#{(["work"] * 190).join(", ")}]\nend\n")
      listed = ->(name) { call.call(name, { path: "a.rb", line: 2 }).then { |d| [d["uses"].size, d["uses"].count { |u| !u["admitted"] }, d["moreUses"]] } }
      assert_equal [[20, 20, 200], [200, 30, 20]], [listed.call("scope_of"), listed.call("uses_of")]
      File.write(File.join(root, "d.rb"), "class (")
      broken = "d.rb:1:"
      [["contract", { path: "a.rb" }], ["scope_of", { declaration: "A#work" }], ["can_use", { path: "a.rb", line: 2, from: "new.rb" }],
       ["check", { files: ["a.rb", "d.rb"] }]].each do |name, arguments|
        answer = call.call(name, arguments)
        assert_equal [true], answer["leftOut"].map { |message| message.start_with?(broken) }, name
        assert_equal ["d.rb"], answer["notChecked"] if name == "check"
      end
      [["contract", { path: "d.rb" }], ["can_use", { path: "a.rb", line: 2, from: "d.rb" }]].each do |name, arguments|
        result = client.call_tool(name:, arguments:)["result"]
        assert_equal [true, true], [result["isError"], result.dig("content", 0, "text").start_with?(broken)]
      end
      File.write(File.join(root, "d.rb"), "")
      File.chmod(0, File.join(root, "d.rb"))
      denied = %w[a.rb d.rb].map { |path| client.call_tool(name: "contract", arguments: { path: }).dig("result", "content", 0, "text") }
      message = "d.rb: no permission to read the file"
      assert_equal [[message], message], [JSON.parse(denied.first)["leftOut"], denied.last] unless Process.uid.zero?
    ensure
      transport&.close
    end
  end
end
