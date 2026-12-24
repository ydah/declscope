# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "open3"

class LSPTest < Minitest::Test
  EXE = File.expand_path("../exe/declscope", __dir__)

  def send_message(message)
    body = JSON.generate(message)
    @stdin.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
    @stdin.flush
  end

  def receive
    length = nil
    while (line = @stdout.gets.chomp) != ""
      length = line[/\d+/].to_i if line.start_with?("Content-Length")
    end
    JSON.parse(@stdout.read(length))
  end

  def request(id, method, params)
    send_message(jsonrpc: "2.0", id:, method:, params:)
    loop do
      message = receive
      return message if message["id"] == id
    end
  end

  def diagnostics_for(uri)
    loop do
      message = receive
      return message.dig("params", "diagnostics") if message.dig("params", "uri") == uri
    end
  end

  def test_diagnostics_actions_hover_and_references
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      File.write(File.join(root, "Gemfile"), "")
      File.write(File.join(root, "a.rb"), "class A\n  private def work = 1\nend\n")
      File.write(File.join(root, "b.rb"), "class B; end\n")
      @stdin, @stdout, _, thread = Open3.popen3(RbConfig.ruby, EXE, "lsp", chdir: root)
      init = request(1, "initialize", { rootUri: "file://#{root}", capabilities: {} })
      assert_equal "utf-16", init.dig("result", "capabilities", "positionEncoding")
      a_uri, b_uri = "file://#{root}/a.rb", "file://#{root}/b.rb"
      send_message(jsonrpc: "2.0", method: "textDocument/didOpen",
                   params: { textDocument: { uri: b_uri, text: "# é\nclass B < A; def run = work; end\n" } })
      diagnostic = diagnostics_for(a_uri).first
      assert_equal ["boundary", { "line" => 1, "character" => 14 }],
                   [diagnostic["code"], diagnostic.dig("range", "start")]
      assert_equal b_uri, diagnostic.dig("relatedInformation", 0, "location", "uri")
      actions = request(2, "textDocument/codeAction",
                        { textDocument: { uri: a_uri }, range: { start: { line: 1, character: 0 }, end: { line: 1, character: 0 } },
                          context: { diagnostics: [diagnostic] } })["result"]
      assert_equal ["Share work with # declscope:shared(descendants)", "Share work with # declscope:shared"],
                   actions.map { |a| a["title"] }
      assert_equal "  # declscope:shared(descendants)\n", actions.first.dig("edit", "changes", a_uri, 0, "newText")
      hover = request(3, "textDocument/hover", { textDocument: { uri: b_uri }, position: { line: 1, character: 24 } })
      assert_includes hover.dig("result", "contents", "value"), "relation: descendants"
      refs = request(4, "textDocument/references", { textDocument: { uri: a_uri }, position: { line: 1, character: 16 },
                                                     context: { includeDeclaration: false } })["result"]
      assert_equal [[b_uri, 1]], refs.map { |r| [r["uri"], r.dig("range", "start", "line")] }
      refs = request(6, "textDocument/references", { textDocument: { uri: b_uri }, position: { line: 1, character: 24 },
                                                     context: { includeDeclaration: false } })["result"]
      assert_equal [[b_uri, 1]], refs.map { |r| [r["uri"], r.dig("range", "start", "line")] }
      at_use = { textDocument: { uri: b_uri }, position: { line: 1, character: 24 } }
      declared = { "start" => { "line" => 1, "character" => 14 }, "end" => { "line" => 1, "character" => 18 } }
      used = { "start" => { "line" => 1, "character" => 23 }, "end" => { "line" => 1, "character" => 27 } }
      assert_equal [{ "uri" => a_uri, "range" => declared }], request(7, "textDocument/definition", at_use)["result"]
      assert_equal({ "range" => used, "placeholder" => "work" }, request(8, "textDocument/prepareRename", at_use)["result"])
      at_end = { textDocument: { uri: b_uri }, position: { line: 1, character: 27 } }
      assert_equal used, request(11, "textDocument/prepareRename", at_end).dig("result", "range")
      changes = request(9, "textDocument/rename", { **at_use, newName: "task" }).dig("result", "changes")
      assert_equal({ a_uri => [{ "range" => declared, "newText" => "task" }], b_uri => [{ "range" => used, "newText" => "task" }] }, changes)
      assert_includes request(10, "textDocument/rename", { **at_use, newName: "run" }).dig("error", "message"), "B already has run"
      File.write(File.join(root, "c.rb"), "class C < Vendor::Base\n  private def work = 1\nend\n")
      send_message(jsonrpc: "2.0", id: 12, method: "textDocument/rename",
                   params: { textDocument: { uri: "file://#{root}/c.rb" }, position: { line: 1, character: 15 }, newName: "job" })
      shown = receive
      assert_equal ["window/showMessage", "declscope: Vendor::Base may also define or use work or job"],
                   [shown["method"], shown.dig("params", "message")]
      assert_equal 1, receive.dig("result", "changes").size
      send_message(jsonrpc: "2.0", method: "textDocument/didChange",
                   params: { textDocument: { uri: b_uri }, contentChanges: [{ text: "class B; end\n" }] })
      assert_empty diagnostics_for(a_uri)
      # A half-typed file keeps its last valid content, and a broken one elsewhere does not matter.
      File.write(File.join(root, "broken.rb"), "class (")
      [["class B < A; def run = work; end\n", 1], ["class B < A; def run = work; def", 1]].each do |text, count|
        send_message(jsonrpc: "2.0", method: "textDocument/didChange",
                     params: { textDocument: { uri: b_uri }, contentChanges: [{ text: }] })
        assert_equal count, diagnostics_for(a_uri).size
      end
      request(5, "shutdown", nil)
      send_message(jsonrpc: "2.0", method: "exit")
      assert thread.value.success?
    ensure
      @stdin&.close
    end
  end
end
