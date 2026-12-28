# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "open3"
require "uri"

class LSPTest < Minitest::Test
  parallelize_me!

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

  def test_no_directive_inside_a_string
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      File.write(File.join(root, "Gemfile"), "")
      File.write(File.join(root, "a.rb"), "class A\n  def go = <<~T\n    \#{@work = 1}\n  T\nend\n")
      File.write(File.join(root, "b.rb"), "class A; def run = @work; end\n")
      @stdin, @stdout, _, thread = Open3.popen3(RbConfig.ruby, EXE, "lsp", chdir: root)
      request(1, "initialize", { rootUri: "file://#{root}", capabilities: {} })
      place = { line: 2, character: 8 }
      actions = request(2, "textDocument/codeAction",
                        { textDocument: { uri: "file://#{root}/a.rb" }, range: { start: place, end: place }, context: { diagnostics: [] } })
      assert_empty actions["result"]
    ensure
      @stdin&.close
      thread&.join
    end
  end

  def test_the_range_of_an_operator_and_of_a_name_beyond_ascii
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      File.write(File.join(root, "Gemfile"), "")
      File.write(File.join(root, "a.rb"), "class A\n  private def 合計 = 1\n  private def []=(k, v); end\nend\n")
      File.write(File.join(root, "b.rb"), "class B < A; def run = [合計, self[1] = 2]; end\n")
      @stdin, @stdout, _, thread = Open3.popen3(RbConfig.ruby, EXE, "lsp", chdir: root)
      request(1, "initialize", { rootUri: "file://#{root}", capabilities: {} })
      send_message(jsonrpc: "2.0", method: "textDocument/didSave", params: { textDocument: { uri: "file://#{root}/a.rb" } })
      columns = %w[a b].map do |name|
        diagnostics_for("file://#{root}/#{name}.rb").map { |found| found["range"].values_at("start", "end").map { |place| place["character"] } }
      end
      assert_equal [[[14, 16], [14, 17]], [[24, 26], [32, 33]]], columns
    ensure
      @stdin&.close
      thread&.join
    end
  end

  def test_a_rename_that_could_miss_a_reference_asks_for_confirmation
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      File.write(File.join(root, "Gemfile"), "")
      File.write(File.join(root, "a.rb"), "class A\n  private def work = 1\nend\n")
      File.write(File.join(root, "b.rb"), "class B < A; def run = work; end\n")
      File.write(File.join(root, "c.rb"), "x.send(:work)\n")
      a_uri, b_uri = "file://#{root}/a.rb", "file://#{root}/b.rb"
      place = { textDocument: { uri: b_uri }, position: { line: 0, character: 24 }, newName: "task" }
      honors = { textDocument: { rename: { honorsChangeAnnotations: true } }, workspace: { workspaceEdit: { documentChanges: true } } }
      [{}, honors].each do |capabilities|
        @stdin, @stdout, _, thread = Open3.popen3(RbConfig.ruby, EXE, "lsp", chdir: root)
        request(1, "initialize", { rootUri: "file://#{root}", capabilities: })
        send_message(jsonrpc: "2.0", method: "textDocument/didOpen",
                     params: { textDocument: { uri: b_uri, version: 7, text: File.read(File.join(root, "b.rb")) } })
        answer = request(2, "textDocument/rename", place)
        next assert_includes answer.dig("error", "message"), "c.rb:1 may also refer to it" if capabilities.empty?

        documents = answer.dig("result", "documentChanges")
        assert_equal [[a_uri, nil], [b_uri, 7]], documents.map { |document| document["textDocument"].values_at("uri", "version") }.sort
        assert_equal [%w[doubt task]], documents.flat_map { |document| document["edits"].map { |edit| edit.values_at("annotationId", "newText") } }.uniq
        assert_equal [true, "Check c.rb:1"], answer.dig("result", "changeAnnotations", "doubt").values_at("needsConfirmation", "description")
        assert_includes request(3, "textDocument/rename", { **place, newName: "run" }).dig("error", "message"), "B already has run"
      ensure
        @stdin&.close
        thread&.join
      end
    end
  end

  def test_questions_about_a_deleted_file
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      File.write(File.join(root, "Gemfile"), "")
      @stdin, @stdout, _, thread = Open3.popen3(RbConfig.ruby, EXE, "lsp", chdir: root)
      request(1, "initialize", { rootUri: "file://#{root}", capabilities: {} })
      place = { line: 2, character: 8 }
      { "hover" => nil, "definition" => [], "references" => [], "prepareRename" => nil }.each do |method, nothing|
        answer = request(method, "textDocument/#{method}", { textDocument: { uri: "file://#{root}/gone.rb" }, position: place })
        assert_equal [nil, nothing], answer.values_at("error", "result"), method
      end
    ensure
      @stdin&.close
      thread&.join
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
      declared = { "start" => { "line" => 1, "character" => 14 }, "end" => { "line" => 1, "character" => 18 } }
      used = { "start" => { "line" => 1, "character" => 23 }, "end" => { "line" => 1, "character" => 27 } }
      assert_equal ["boundary", declared], diagnostic.values_at("code", "range")
      assert_equal({ "uri" => b_uri, "range" => used }, diagnostic.dig("relatedInformation", 0, "location"))
      at_use = diagnostics_for(b_uri).first
      assert_equal [3, used, "method A#work is private to a.rb"], at_use.values_at("severity", "range", "message")
      assert_equal({ "uri" => a_uri, "range" => declared }, at_use.dig("relatedInformation", 0, "location"))
      actions = request(2, "textDocument/codeAction",
                        { textDocument: { uri: a_uri }, range: { start: { line: 1, character: 0 }, end: { line: 1, character: 0 } },
                          context: { diagnostics: [diagnostic] } })["result"]
      assert_equal ["Share A#work with # declscope:shared(descendants)", "Share A#work with # declscope:shared"],
                   actions.map { |a| a["title"] }
      assert_equal "  # declscope:shared(descendants)\n", actions.first.dig("edit", "changes", a_uri, 0, "newText")
      assert_equal actions, request(13, "textDocument/codeAction", { textDocument: { uri: b_uri }, range: used, context: {} })["result"]
      hover = request(3, "textDocument/hover", { textDocument: { uri: b_uri }, position: { line: 1, character: 24 } })
      assert_includes hover.dig("result", "contents", "value"), "relation: descendants"
      refs = request(4, "textDocument/references", { textDocument: { uri: a_uri }, position: { line: 1, character: 16 },
                                                     context: { includeDeclaration: false } })["result"]
      assert_equal [[b_uri, 1]], refs.map { |r| [r["uri"], r.dig("range", "start", "line")] }
      refs = request(6, "textDocument/references", { textDocument: { uri: b_uri }, position: { line: 1, character: 24 },
                                                     context: { includeDeclaration: false } })["result"]
      assert_equal [[b_uri, 1]], refs.map { |r| [r["uri"], r.dig("range", "start", "line")] }
      at_use = { textDocument: { uri: b_uri }, position: { line: 1, character: 24 } }
      refs = request(14, "textDocument/references", { **at_use, context: { includeDeclaration: true } })["result"]
      assert_equal [{ "uri" => a_uri, "range" => declared }, { "uri" => b_uri, "range" => used }], refs
      assert_equal [{ "uri" => a_uri, "range" => declared }], request(7, "textDocument/definition", at_use)["result"]
      assert_equal({ "range" => used, "placeholder" => "work" }, request(8, "textDocument/prepareRename", at_use)["result"])
      at_end = { textDocument: { uri: b_uri }, position: { line: 1, character: 27 } }
      assert_equal used, request(11, "textDocument/prepareRename", at_end).dig("result", "range")
      changes = request(9, "textDocument/rename", { **at_use, newName: "task" }).dig("result", "changes")
      assert_equal({ a_uri => [{ "range" => declared, "newText" => "task" }], b_uri => [{ "range" => used, "newText" => "task" }] }, changes)
      assert_includes request(10, "textDocument/rename", { **at_use, newName: "run" }).dig("error", "message"), "B already has run"
      File.write(File.join(root, "c.rb"), "class C < Vendor::Base\n  private def work = 1\n  def go = work\nend\n")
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
      change = ->(uri, text) do
        send_message(jsonrpc: "2.0", method: "textDocument/didChange", params: { textDocument: { uri: }, contentChanges: [{ text: }] })
      end
      change.call(b_uri, "class B < A; def run = work; end\n")
      assert_equal 1, diagnostics_for(a_uri).size
      assert_equal 1, diagnostics_for(b_uri).size
      # What stays the same is not sent again.
      ["class B < A; def run = work; def", "class B < A; def run = work; end # more\n"].each { |text| change.call(b_uri, text) }
      send_message(jsonrpc: "2.0", id: 15, method: "textDocument/definition", params: at_use)
      assert_equal 15, receive["id"]
      change.call(b_uri, "class B; end\n")
      assert_empty diagnostics_for(a_uri)
      assert_empty diagnostics_for(b_uri)
      change.call(a_uri, "class A\n  # declscope:private\n  private def work = 1\nend\n")
      unused = diagnostics_for(a_uri).first
      assert_equal ["unused", { "start" => { "line" => 1, "character" => 2 }, "end" => { "line" => 1, "character" => 21 } }], unused.values_at("code", "range")
      action = request(16, "textDocument/codeAction", { textDocument: { uri: a_uri }, range: unused["range"], context: {} })["result"].first
      assert_equal "Remove the unused directive", action["title"]
      assert_equal [{ "range" => { "start" => { "line" => 1, "character" => 0 }, "end" => { "line" => 2, "character" => 0 } }, "newText" => "" }],
                   action.dig("edit", "changes", a_uri)
      # Fixing all on save tidies directives and leaves crossings to a person.
      change.call(b_uri, "class B < A; def run = work; end\n")
      asked = ->(id, *only) do
        request(id, "textDocument/codeAction", { textDocument: { uri: a_uri }, range: unused["range"], context: { diagnostics: [], only: } })["result"]
      end
      assert_equal [["source.fixAll.declscope", action["edit"]]], asked.call(17, "source.fixAll").map { |a| a.values_at("kind", "edit") }
      assert_equal ["quickfix"], asked.call(18, "quickfix").map { |a| a["kind"] }
      assert_empty asked.call(19, "source.organizeImports")
      change.call(a_uri, "class A\n  private def work = 1\nend\n")
      assert_empty asked.call(20, "source.fixAll.declscope")
      request(5, "shutdown", nil)
      send_message(jsonrpc: "2.0", method: "exit")
      assert thread.value.success?
    ensure
      @stdin&.close
    end
  end

  def test_documents_outside_the_project_and_messages_that_fail
    Dir.mktmpdir do |dir|
      root = File.join(File.realpath(dir), "\u65E5\u672C")
      Dir.mkdir(root)
      File.write(File.join(root, "Gemfile"), "")
      File.binwrite(File.join(root, "a.rb"), "# encoding: euc-jp\nclass A\n  X = '\xC6\xFC'; private def work = 1\nend\n")
      File.write(File.join(root, "b.rb"), "class B < A; def run = work; end\n")
      # Clients differ in what they escape.
      a_uri, b_uri = ["a.rb", "b.rb"].map { |name| "file://#{root}/#{name}" }
      # Without a reference, garbage collection closes standard error, and the server ends when it writes there.
      @stdin, @stdout, @stderr = Open3.popen3({ "DECLSCOPE_SERVER" => "0" }, RbConfig.ruby, EXE, "lsp", chdir: root)
      request(1, "initialize", { rootUri: "file://#{root}", capabilities: {} })
      open = ->(uri, text) { send_message(jsonrpc: "2.0", method: "textDocument/didOpen", params: { textDocument: { uri:, text: } }) }
      hover = lambda do |uri|
        request(2, "textDocument/hover", { textDocument: { uri: }, position: { line: 0, character: 24 } }).slice("result", "error")
      end
      open.call(b_uri, File.read(File.join(root, "b.rb")))
      ["untitled:Untitled-1", "git:#{b_uri.delete_prefix('file://')}?old", "file:///elsewhere/z.rb"].each do |uri|
        open.call(uri, "class B; end\n")
        assert_equal({ "result" => nil }, hover.call(uri))
      end
      assert_includes request(3, "textDocument/hover", {}).fetch("error").fetch("message"), "nil"
      ["{a}", "[]", ""].each { |body| @stdin.write("Content-Length: #{body.size}\r\n\r\n#{body}") }
      assert_includes hover.call(b_uri).dig("result", "contents", "value"), "A#work"
      place = request(4, "textDocument/definition", { textDocument: { uri: b_uri }, position: { line: 0, character: 24 } }).dig("result", 0)
      assert_equal [URI.encode_uri_component("\u65E5\u672C"), "a.rb"], place["uri"].split("/").last(2)
      assert_equal({ "line" => 2, "character" => 23 }, place.dig("range", "start"))
    ensure
      @stdin&.close
    end
  end

  def test_changes_outside_the_editor_and_changes_that_wait
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      write = ->(name, text) { File.write(File.join(root, name), text) }
      write.call("Gemfile", "")
      write.call("a.rb", "class A\n  private def work = 1\nend\n")
      write.call("b.rb", "class B; end\n")
      @stdin, @stdout, @stderr = Open3.popen3({ "DECLSCOPE_SERVER" => "0" }, RbConfig.ruby, EXE, "lsp", chdir: root)
      a_uri, b_uri = "file://#{root}/a.rb", "file://#{root}/b.rb"
      request(1, "initialize", { rootUri: "file://#{root}", capabilities: { workspace: { didChangeWatchedFiles: { dynamicRegistration: true } } } })
      send_message(jsonrpc: "2.0", method: "initialized", params: {})
      registration = receive
      assert_equal "workspace/didChangeWatchedFiles", registration.dig("params", "registrations", 0, "method")
      send_message(jsonrpc: "2.0", id: registration["id"], result: nil)
      changed = { jsonrpc: "2.0", method: "workspace/didChangeWatchedFiles", params: { changes: [] } }

      write.call("b.rb", "class B < A; def run = work; end\n")
      send_message(changed)
      assert_equal 1, diagnostics_for(a_uri).size
      assert_equal 1, diagnostics_for(b_uri).size
      write.call(".declscope.yaml", "unknown: 1\n")
      send_message(changed)
      shown = receive
      assert_equal ["window/showMessage", 1], [shown["method"], shown.dig("params", "type")]
      File.delete(File.join(root, ".declscope.yaml"))
      write.call("b.rb", "class B; end\n")
      send_message(jsonrpc: "2.0", method: "textDocument/didSave", params: { textDocument: { uri: b_uri } })
      assert_empty diagnostics_for(a_uri)
      assert_empty diagnostics_for(b_uri)

      # Changes that arrive together are analyzed once, and a question is answered from the last.
      texts = ["class B < A; def run = work; end\n", "class B; end\n", "class B < A; def go = work; end\n"]
      messages = texts.map { |text| { jsonrpc: "2.0", method: "textDocument/didChange", params: { textDocument: { uri: b_uri }, contentChanges: [{ text: }] } } }
      messages << { jsonrpc: "2.0", id: 2, method: "textDocument/definition", params: { textDocument: { uri: b_uri }, position: { line: 0, character: 23 } } }
      @stdin.write(messages.map { |message| JSON.generate(message).then { |body| "Content-Length: #{body.bytesize}\r\n\r\n#{body}" } }.join)
      @stdin.flush
      answer = receive
      assert_equal [2, a_uri], [answer["id"], answer.dig("result", 0, "uri")]
      assert_equal [a_uri, b_uri], Array.new(2) { receive.dig("params", "uri") }.sort
    ensure
      @stdin&.close
    end
  end
end
