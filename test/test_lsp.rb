# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "open3"
require "uri"
require "minitest/mock"
require "declscope"
require "declscope/lsp"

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

  # On Windows a path starts with a drive, and text mode would change the line ends of a message.
  def test_uris_and_messages_on_any_system
    [false, true].each do |shared|
      Dir.mktmpdir do |dir|
        base = "file:///#{File.realpath(dir).delete_prefix("/").sub(":", "%3A")}"
        { "Gemfile" => "", "a.rb" => "class A\n  private def work = 1\nend\n", "b.rb" => "class B < A; def run = work; end\n" }
          .each { |name, text| File.binwrite(File.join(dir, name), text) }
        env = { "DECLSCOPE_SERVER" => shared ? nil : "0" }
        if shared
          _, log, server = Open3.popen2e(env, RbConfig.ruby, EXE, "server", chdir: dir)
          assert_match(/serving/, log.gets)
        end
        @stdin, @stdout, _, thread = Open3.popen3(env, RbConfig.ruby, EXE, "lsp", chdir: dir)
        [@stdin, @stdout].each(&:binmode)
        request(1, "initialize", { rootUri: base, capabilities: {} })
        send_message(jsonrpc: "2.0", method: "textDocument/didSave", params: { textDocument: { uri: "#{base}/a.rb" } })
        assert_equal 1, diagnostics_for("#{base}/a.rb").size
        place = { textDocument: { uri: "#{base}/a.rb" }, position: { line: 1, character: 15 } }
        assert_equal ["#{base}/b.rb"], request(2, "textDocument/references", place)["result"].map { |use| use["uri"] }
        send_message(jsonrpc: "2.0", method: "exit")
      ensure
        @stdin&.close
        # Windows deletes no directory that a process works in.
        thread&.join
        if server
          Process.kill(:KILL, server.pid)
          server.join
          File.delete(Declscope::Client.socket_path(dir))
        end
      end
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

  def test_unused_declarations_are_looked_for_once_the_client_is_quiet
    [{}, LSPAnswersTest::FADES].each do |capabilities|
      Dir.mktmpdir do |dir|
        root = File.realpath(dir)
        { "Gemfile" => "", "Gemfile.lock" => LSPAnswersTest::LOCK, "a.rb" => "class Quince\n  private def work = 1\nend\n" }
          .each { |name, text| File.write(File.join(root, name), text) }
        @stdin, @stdout, _, thread = Open3.popen3(RbConfig.ruby, EXE, "lsp", chdir: root)
        request(1, "initialize", { rootUri: "file://#{root}", capabilities: })
        send_message(jsonrpc: "2.0", method: "textDocument/didSave", params: { textDocument: { uri: "file://#{root}/a.rb" } })
        assert_equal !capabilities.empty?, !@stdout.wait_readable(capabilities.empty? ? 2 : 20).nil?
        assert_equal ["unreferenced"], receive.dig("params", "diagnostics").map { |found| found["code"] } unless capabilities.empty?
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
      @stdin, @stdout, stderr = Open3.popen3({ "DECLSCOPE_SERVER" => "0" }, RbConfig.ruby, EXE, "lsp", chdir: root)
      # Nobody has to read the log of failures.
      stderr.close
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

# Questions to a server in this process.
class LSPAnswersTest < Minitest::Test
  WATCHES = { workspace: { didChangeWatchedFiles: { dynamicRegistration: true } } }.freeze
  A = "class A\n  private def work = 1\nend\n"

  def setup
    @root = File.realpath(Dir.mktmpdir)
    write("Gemfile", "")
    write("a.rb", A)
    write("b.rb", "class B < A; def run = work; end\n")
  end

  def teardown = FileUtils.remove_entry(@root)

  def write(path, text) = File.write(File.join(@root, path), text)
  def uri(path) = "file://#{@root}/#{path}"

  def start(capabilities = {}, params = { rootUri: "file://#{@root}" })
    @output = StringIO.new
    @server = Declscope::LSP.new(output: @output)
    ask("initialize", { **params, capabilities: })
  end

  # Strings as keys, as a client sends and receives them.
  def ask(method, params = nil, id: 1)
    answer = @server.handle(JSON.parse(JSON.generate({ jsonrpc: "2.0", id:, method:, params: }.compact)))
    answer && JSON.parse(JSON.generate(answer))
  end

  def tell(method, params = nil) = assert_nil(ask(method, params, id: nil))
  def at(path, line, character, **more) = { textDocument: { uri: uri(path) }, position: { line:, character: }, **more }
  def type(path, text, method: "didChange") = tell("textDocument/#{method}", { textDocument: { uri: uri(path), text: }, contentChanges: [{ text: }] })

  # What the server sent since the last look.
  def sent
    body = @output.string.b
    @output.truncate(0)
    @output.rewind
    body.split(/Content-Length: \d+\r\n\r\n/n).drop(1).map { |text| JSON.parse(text.force_encoding("UTF-8")) }
  end

  # The diagnostics sent for each file, as line, column and severity.
  def published
    @server.publish
    sent.select { |message| message["method"] == "textDocument/publishDiagnostics" }.to_h do |message|
      [File.basename(message.dig("params", "uri")), message.dig("params", "diagnostics").map { |d| [*d.dig("range", "start").values_at("line", "character"), d["severity"]] }]
    end
  end

  def actions(path, line, last = line, **context)
    range = { start: { line:, character: 0 }, end: { line: last, character: 0 } }
    ask("textDocument/codeAction", { textDocument: { uri: uri(path) }, range:, context: })["result"]
  end

  def test_what_the_server_offers
    expected = { "positionEncoding" => "utf-16", "textDocumentSync" => { "openClose" => true, "change" => 1, "save" => true }, "hoverProvider" => true,
                 "codeActionProvider" => { "codeActionKinds" => ["quickfix", "source.fixAll.declscope"] }, "referencesProvider" => true,
                 "definitionProvider" => true, "renameProvider" => { "prepareProvider" => true } }
    assert_equal expected, start.dig("result", "capabilities")
    tell("initialized", {})
    assert_empty sent
    start(WATCHES)
    tell("initialized", {})
    patterns = sent.first.dig("params", "registrations", 0, "registerOptions", "watchers").map { |watcher| watcher["globPattern"] }
    assert_equal [".rb", ".erb", ".gemspec"], [".rb", ".erb", ".gemspec"] & patterns.first[/\{(.*)\}/, 1].split(",")
  end

  def test_where_the_project_is
    [{ workspaceFolders: [{ uri: "file://#{@root}", name: "x" }] }, { rootPath: @root }, { rootUri: nil, workspaceFolders: nil, rootPath: @root }].each do |params|
      start({}, params)
      assert_equal %w[a.rb b.rb], published.keys.sort, params.inspect
    end
    Dir.chdir(@root) { start({}, {}) }
    assert_equal %w[a.rb b.rb], published.keys.sort
  end

  def test_what_the_server_cannot_answer
    start
    unknown = { "jsonrpc" => "2.0", "id" => 1, "error" => { "code" => -32_601, "message" => "unknown method textDocument/nope" } }
    assert_equal unknown, ask("textDocument/nope", {})
    tell("$/setTrace", {})
    assert_nil actions("../c.rb", 0)
    assert_nil ask("textDocument/codeAction", { textDocument: { uri: "untitled:Untitled-1" } })["result"]
    answer = nil
    _, log = capture_io { answer = ask("textDocument/hover", {}) }
    assert_equal [-32_603, true], [answer.dig("error", "code"), log.include?("NoMethodError")]
    refute_includes log, "\e["
    # What a person did wrong is no failure of the server.
    _, log = capture_io { answer = ask("textDocument/rename", at("a.rb", 0, 0, newName: "x")) }
    assert_equal ["", { "code" => -32_603, "message" => "no private declaration here" }], [log, answer["error"]]
    _, log = capture_io { @server.stub(:send_changes, ->(_) { raise "odd" }) { 2.times { @server.publish } } }
    assert_equal [1, 2], [sent.size, log.scan("odd (RuntimeError)").size]
  end

  def test_findings_that_move
    start
    assert_equal({ "a.rb" => [[1, 14, 1]], "b.rb" => [[0, 23, 3]] }, published)
    type("a.rb", "\n#{A}")
    # The other file says where the declaration is.
    assert_equal({ "a.rb" => [[2, 14, 1]], "b.rb" => [[0, 23, 3]] }, published)
    type("b.rb", "\nclass B < A; def run = work; end\n")
    assert_equal({ "a.rb" => [[2, 14, 1]], "b.rb" => [[1, 23, 3]] }, published)
    assert_empty published
    assert_equal 2, ask("textDocument/definition", at("b.rb", 1, 24)).dig("result", 0, "range", "start", "line")
    type("a.rb", "# \u65E5\n# \u65E5\n#{A}")
    assert_equal 3, ask("textDocument/definition", at("b.rb", 1, 24)).dig("result", 0, "range", "start", "line")
  end

  def test_only_what_the_client_tells_of_is_read_again_when_it_watches
    start(WATCHES)
    tell("initialized", {})
    assert_equal 2, published.size
    changed = ->(*paths, type: 2) { tell("workspace/didChangeWatchedFiles", { changes: paths.map { |path| { uri: uri(path), type: } } }) }
    apart, crossing = "class B; end\n", "class B < A; def run = work; end\n"
    # The client would tell of b.rb. Until then, none of these has a reason to look at it.
    write("b.rb", apart)
    type("a.rb", A, method: "didOpen")
    # What the client has open counts instead of the file.
    write("a.rb", "class A; end\n")
    tell("textDocument/didSave", { textDocument: { uri: uri("a.rb") } })
    changed.("a.rb")
    changed.(*["a.rb"] * 20)
    assert_empty published
    write("a.rb", A)
    tell("textDocument/didClose", { textDocument: { uri: uri("a.rb") } })
    assert_empty published
    changed.("b.rb")
    assert_equal({ "a.rb" => [], "b.rb" => [] }, published)
    # A question right after the change is answered from the new content.
    write("b.rb", crossing)
    changed.("b.rb")
    assert_equal 1, ask("textDocument/definition", at("b.rb", 0, 24))["result"].size
    assert_equal 2, published.size

    [["b.rb", { type: 1 }], ["b.rb", { type: 3 }], ["b.rb", "gone.rb", {}], ["a.rb", ".declscope.yaml", {}], ["a.rb"] * 21, []].each do |*paths, last|
      paths, options = last.is_a?(Hash) ? [paths, last] : [[*paths, last].compact, {}]
      write("b.rb", apart)
      changed.(*paths, **options)
      assert_equal({ "a.rb" => [], "b.rb" => [] }, published, paths.inspect)
      write("b.rb", crossing)
      changed.("b.rb")
      assert_equal 2, published.size
    end
    type("b.rb", apart, method: "didOpen")
    assert_equal({ "a.rb" => [], "b.rb" => [] }, published)
    tell("textDocument/didClose", { textDocument: { uri: uri("b.rb") } })
    assert_equal 2, published.size
    type("b.rb", apart, method: "didOpen")
    File.delete(File.join(@root, "b.rb"))
    published
    tell("textDocument/didClose", { textDocument: { uri: uri("b.rb") } })
    assert_empty published
    assert_nil ask("textDocument/hover", at("b.rb", 0, 6))["result"]
  end

  # Two classes that define, call and share what others may have.
  def random_text(rng)
    names = %w[one two three]
    %w[A B C D].sample(2, random: rng).sort.map do |own|
      parent = ("A"...own).to_a.sample(random: rng)
      lines = Array.new(rng.rand(1..3)) do |i|
        name = names.sample(random: rng)
        ["private def #{name} = @#{name} = 1", "def go#{i} = [#{name}, @#{name}]", "# declscope:#{%w[shared private shared(descendants) nope].sample(random: rng)}\n  private def #{name} = 1"].sample(random: rng)
      end
      "class #{own}#{" < #{parent}" if parent && rng.rand < 0.7}\n  #{lines.join("\n  ")}\nend\n"
    end.join
  end

  # What a client that sees every change is told equals what a new server tells about the same state.
  # DECLSCOPE_SEEDS=1..200 runs more sequences than the default.
  FADES = { textDocument: { publishDiagnostics: { tagSupport: { valueSet: [1, 2] } } } }.freeze
  LOCK = "GEM\n  remote: https://rubygems.org/\n  specs:\n    prism (#{Prism::VERSION})\n\nDEPENDENCIES\n  prism\n"

  def test_unused_declarations_fade
    write("Gemfile.lock", LOCK)
    text = "class Quince\n  private def spare = 1\n  private def odd = 1 # declscope:ignore unreferenced\nend\n"
    write("c.rb", text)
    start(FADES)
    assert_equal %w[a.rb b.rb], published.keys.sort
    @server.search
    hint = sent.first["params"]["diagnostics"]
    assert_equal [[4, [1], "unreferenced", "nothing refers to private method Quince#spare"]], hint.map { |found| found.values_at("severity", "tags", "code", "message") }
    assert_equal({ "start" => { "line" => 1, "character" => 14 }, "end" => { "line" => 1, "character" => 19 } }, hint.first["range"])
    type("c.rb", "\n#{text}", method: "didOpen")
    # Without a look at the changes first.
    assert_equal [["Remove method Quince#spare", [{ "range" => { "start" => { "line" => 2, "character" => 0 }, "end" => { "line" => 3, "character" => 0 } }, "newText" => "" }]]],
                 actions("c.rb", 2).map { |action| [action["title"], action.dig("edit", "changes", uri("c.rb"))] }
    assert_equal [[], []], [actions("c.rb", 3), actions("a.rb", 2)]
    # It moves with the text and goes at the first use, without another search.
    type("c.rb", text, method: "didOpen")
    type("c.rb", "\n#{text}")
    assert_equal({ "c.rb" => [[2, 14, 4]] }, published)
    type("c.rb", text.sub("class Quince\n", "class Quince\n  def go = spare\n"))
    assert_equal({ "c.rb" => [] }, published)
    File.delete(File.join(@root, "Gemfile.lock"))
    type("c.rb", text)
    assert_empty published
    @server.search
    assert_empty sent
  end

  def test_no_edits_in_a_file_with_a_syntax_error
    start
    type("a.rb", A, method: "didOpen")
    refute_empty actions("a.rb", 1)
    type("a.rb", "# x\n#{A}def (")
    assert_empty actions("a.rb", 1)
    type("a.rb", "# x\n#{A}")
    refute_empty actions("a.rb", 2)
  end

  def test_a_client_that_watches_is_told_what_a_new_server_tells
    first, last = ENV.fetch("DECLSCOPE_SEEDS", "1..4").split("..").map { |n| Integer(n) }
    told = 0
    (first..last).each do |seed|
      rng, held, shown = Random.new(seed), {}, {}
      Dir.children(@root).each { |name| File.delete(File.join(@root, name)) }
      files = %w[a.rb b.rb c.rb d.rb]
      files.each { |path| write(path, random_text(rng)) }
      start(WATCHES)
      server, output = @server, @output
      40.times do |step|
        changes = []
        change = lambda do |path, text|
          before = File.exist?(File.join(@root, path))
          text ? write(path, text) : (File.delete(File.join(@root, path)) if before)
          changes << { uri: uri(path), type: before && text ? 2 : (text ? 1 : 3) } if text || before
        end
        rng.rand(1..3).times do
          path = files.sample(random: rng)
          case rng.rand(8)
          when 0 then type(path, held[path] = File.exist?(File.join(@root, path)) && rng.rand < 0.5 ? File.read(File.join(@root, path)) : random_text(rng), method: "didOpen") unless held.key?(path)
          when 1, 2 then type(path, held[path] = random_text(rng)) if held.key?(path)
          when 3
            next unless held.key?(path)

            change.(path, held[path])
            tell("textDocument/didSave", { textDocument: { uri: uri(path) } })
          when 4 then tell("textDocument/didClose", { textDocument: { uri: uri(path) } }) if held.delete(path)
          when 5 then change.(path, random_text(rng))
          when 6 then change.(path, rng.rand < 0.5 ? nil : random_text(rng))
          else
            change.(*[["view.erb", "<%= #{%w[one two].sample(random: rng)} %>"], [".declscope.yaml", ["{}", "rules: {surplus: off}", "filter: {omit: [b.rb]}"].sample(random: rng)]].sample(random: rng))
          end
        end
        tell("workspace/didChangeWatchedFiles", { changes: }) if changes.any?
        next if rng.rand < 0.3

        shown.merge!(published)
        start
        held.each { |path, text| type(path, text, method: "didOpen") }
        fresh = published
        told += fresh.size
        assert_equal fresh.reject { |_, found| found.empty? }, shown.reject { |_, found| found.empty? }, "seed #{seed}, step #{step}"
        @server, @output = server, output
      end
    end
    assert_operator told, :>, 100
  end

  def test_files_that_nobody_watches_are_read_again
    start(WATCHES)
    tell("initialized", {})
    assert_equal 2, published.size
    @server.handle({ "id" => "watch", "error" => { "code" => 1 } })
    write("b.rb", "class B; end\n")
    type("a.rb", "#{A}\n")
    assert_equal({ "a.rb" => [], "b.rb" => [] }, published)
  end

  def test_a_closed_file_is_as_on_disk
    start(WATCHES)
    tell("initialized", {})
    @server.handle({ "id" => "watch", "result" => nil })
    type("b.rb", File.read(File.join(@root, "b.rb")), method: "didOpen")
    assert_equal %w[a.rb b.rb], published.keys.sort
    type("b.rb", "class B; end\n")
    assert_equal({ "a.rb" => [], "b.rb" => [] }, published)
    tell("textDocument/didClose", { textDocument: { uri: uri("b.rb") } })
    assert_equal %w[a.rb b.rb], published.keys.sort
    type("a.rb", "\n#{A}")
    assert_equal({ "a.rb" => [[2, 14, 1]], "b.rb" => [[0, 23, 3]] }, published)
  end

  def test_columns_beyond_ascii
    write("b.rb", "class B < A; def run = [\"\u{1F600}\u65E5\", work]; end\n")
    text = File.read(File.join(@root, "b.rb"))
    { {} => text[/.*(?=work)/].encode("UTF-16LE").bytesize / 2, { general: { positionEncodings: %w[utf-16 utf-8] } } => text[/.*(?=work)/].bytesize }.each do |capabilities, column|
      assert_equal capabilities.empty? ? "utf-16" : "utf-8", start(capabilities).dig("result", "capabilities", "positionEncoding")
      assert_equal [[0, column, 3]], published["b.rb"]
      [column, column + 4].each { |character| assert_equal "work", ask("textDocument/prepareRename", at("b.rb", 0, character)).dig("result", "placeholder") }
      [2, 1].each { |before| assert_empty ask("textDocument/definition", at("b.rb", 0, column - before))["result"] }
    end
  end

  def test_columns_between_characters_and_in_text_without_an_encoding
    write("a.rb", "class A\n  X = \"\u65E5\"; private def \u5408\u8A08 = 1\nend\n")
    write("b.rb", "class B < A; def run = \u5408\u8A08; end\n")
    start
    assert_equal({ "a.rb" => [[1, 23, 1]], "b.rb" => [[0, 23, 3]] }, published)
    assert_equal({ "start" => { "line" => 1, "character" => 23 }, "end" => { "line" => 1, "character" => 25 } },
                 ask("textDocument/definition", at("b.rb", 0, 24)).dig("result", 0, "range"))
    type("a.rb", "class A\n\n  X = \"\u65E5\"; private def \u5408\u8A08 = 1\nend\n")
    assert_equal({ "line" => 2, "character" => 23 }, ask("textDocument/definition", at("b.rb", 0, 24)).dig("result", 0, "range", "start"))
    type("a.rb", "", method: "didClose")
    ask("textDocument/definition", at("b.rb", 0, 24))
    # What an answer looked at may change before the next look.
    write("a.rb", "class A\n\n\n  X = \"\u65E5\"; private def \u5408\u8A08 = 1\nend\n")
    assert_equal({ "a.rb" => [[3, 23, 1]], "b.rb" => [[0, 23, 3]] }, published)
    # Bytes that are no characters count as themselves.
    File.binwrite(File.join(@root, "b.rb"), "# encoding: binary\nclass B < A\n  X = '\xFF'; def run = work\nend\n")
    write("a.rb", "class A; private def work = 1; end\n")
    start
    assert_equal({ "a.rb" => [[0, 21, 1]], "b.rb" => [[2, 21, 3]] }, published)
    assert_equal({ "start" => { "line" => 0, "character" => 21 }, "end" => { "line" => 0, "character" => 25 } },
                 ask("textDocument/definition", at("b.rb", 2, 21)).dig("result", 0, "range"))
  end

  def test_the_place_to_rename
    write("a.rb", "class A\n  private def work = 1\n  def go = work\n  def on = work\n  def up = [work, work]\nend\n")
    start
    [[2, 11], [3, 11], [4, 12], [4, 18]].each do |line, character|
      place = ask("textDocument/prepareRename", at("a.rb", line, character + 1)).dig("result", "range", "start")
      assert_equal [line, character], place.values_at("line", "character")
    end
    write("c.rb", "module C\n  private def rest = 1\n  def go = rest\nend\n")
    ask("textDocument/rename", at("c.rb", 1, 15, newName: "last"))
    shown = sent.first
    assert_equal ["window/showMessage", 2, "declscope: what includes C may also define or use rest or last"], [shown["method"], *shown["params"].values_at("type", "message")]
  end

  def test_how_many_places_to_check_are_listed
    honors = { textDocument: { rename: { honorsChangeAnnotations: true } }, workspace: { workspaceEdit: { documentChanges: true } } }
    { 20 => "", 21 => ", 1 more", 23 => ", 3 more" }.each do |count, more|
      write("c.rb", "x.send(:work)\n" * count)
      start(honors)
      places = Array.new([count, 20].min) { |i| "c.rb:#{i + 1}" }.join(", ")
      described = ask("textDocument/rename", at("a.rb", 1, 15, newName: "task")).dig("result", "changeAnnotations", "doubt", "description")
      assert_equal "Check #{places}#{more}", described
    end
  end

  def test_actions_are_for_the_lines_asked_about
    write("c.rb", "class C\n  def go = 1\nend\n")
    write("d.rb", "\n\nclass D\n  # declscope:private\n  private def own = 1\n  def go = own\nend\n")
    start
    titles = ->(*place) { actions(*place).map { |action| action["title"] } }
    shares = ["Share A#work with # declscope:shared(descendants)", "Share A#work with # declscope:shared"]
    assert_equal [[], shares, []], [0, 1, 2].map { |line| titles.call("a.rb", line) }
    assert_equal [shares, []], [titles.call("b.rb", 0), titles.call("c.rb", 0)]
    assert_equal [[], [], shares], [titles.call("a.rb", 2, 3), titles.call("a.rb", 0, 0), titles.call("a.rb", 0, 2)]
    # Someone chose the scope of a declaration with a directive.
    write("e.rb", "class E\n  # declscope:shared(d)\n  private def far = 1\nend\nclass A; def on(e) = 1; end\n")
    write("f.rb", "class F < E; def go = far; end\n")
    start
    assert_equal [[], []], [titles.call("e.rb", 2), titles.call("f.rb", 0)]
    assert_equal [true, false], actions("a.rb", 1).map { |action| action["isPreferred"] }
    assert_equal [["Remove the unused directive", true]], actions("d.rb", 3).map { |action| action.values_at("title", "isPreferred") }
  end

  def test_an_action_that_would_cause_another_finding_is_left_out
    # Either directive may go, but not both.
    write("a.rb", "# declscope:shared\nclass A\n  # declscope:shared\n  private def work = 1\nend\n")
    start
    assert_equal({ "a.rb" => [[0, 0, 1], [2, 2, 1]] }, published)
    assert_empty actions("a.rb", 0, 4)
    start
    assert_empty actions("a.rb", 0, 4, only: ["source.fixAll"])
  end
end
