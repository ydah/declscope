# frozen_string_literal: true

require "json"
require "uri"
require_relative "workspace"

module Declscope
  # A language server over stdio: diagnostics, scope code actions, hover, definitions, references and
  # renames of private declarations.
  class LSP
    # workspaces: returns a workspace for a root. lock: held while handling a message, for a
    # workspace that shares its state.
    def initialize(input: $stdin, output: $stdout, workspaces: ->(root) { Workspace.new(root:) }, lock: Mutex.new)
      @input, @output, @workspaces, @lock = input, output, workspaces, lock
      @published = []
    end

    def run
      while (message = read)
        response = @lock.synchronize { handle(message) }
        write(response) if response
        break if message["method"] == "exit"
      end
    end

    def handle(message)
      id, method, params = message.values_at("id", "method", "params")
      result = case method
               when "initialize" then initialize_server(params)
               when "initialized", "$/cancelRequest", "textDocument/didSave", "exit" then return
               when "shutdown" then nil
               when "textDocument/didOpen", "textDocument/didChange", "textDocument/didClose"
                 document(method, params)
                 return
               when "textDocument/hover" then hover(params)
               when "textDocument/codeAction" then code_actions(params)
               when "textDocument/references" then references(params)
               when "textDocument/definition" then definition(params)
               when "textDocument/prepareRename" then prepare_rename(params)
               when "textDocument/rename" then rename(params)
               else
                 return id && { jsonrpc: "2.0", id:, error: { code: -32_601, message: "unknown method #{method}" } }
               end
      { jsonrpc: "2.0", id:, result: }
    rescue Error, ArgumentError, SystemCallError => e
      { jsonrpc: "2.0", id:, error: { code: -32_603, message: e.message } } if id
    end

    private

    def initialize_server(params)
      uri = params["rootUri"] || (params["workspaceFolders"] || []).first&.fetch("uri")
      root = uri ? path_of(uri) : params["rootPath"] || Project.root
      @workspace = @workspaces.call(File.realpath(root))
      encodings = params.dig("capabilities", "general", "positionEncodings") || []
      @utf8 = encodings.include?("utf-8")
      { capabilities: { positionEncoding: @utf8 ? "utf-8" : "utf-16",
                        textDocumentSync: { openClose: true, change: 1, save: true },
                        hoverProvider: true, codeActionProvider: { codeActionKinds: ["quickfix"] },
                        referencesProvider: true, definitionProvider: true,
                        renameProvider: { prepareProvider: true } },
        serverInfo: { name: "declscope", version: VERSION } }
    end

    def document(method, params)
      path = relative(params.dig("textDocument", "uri"))
      case method
      when "textDocument/didClose" then @workspace.close(path)
      when "textDocument/didOpen" then @workspace.open(path, params.dig("textDocument", "text"))
      else @workspace.open(path, params["contentChanges"].last.fetch("text"))
      end
      publish
    end

    def publish
      groups = refresh.analysis.diagnostics.group_by(&:path)
      (@published - groups.keys).each { |path| notify(path, []) }
      groups.each do |path, findings|
        notify(path, findings.map { |d| diagnostic(d) })
      end
      @published = groups.keys
    end

    def notify(path, diagnostics)
      write(jsonrpc: "2.0", method: "textDocument/publishDiagnostics",
            params: { uri: uri_of(path), diagnostics: })
    end

    def diagnostic(finding)
      start = position(finding.path, finding.line, finding.column - 1)
      related = finding.related.map do |u|
        at = position(u[:path], u[:line], u[:column] - 1)
        { location: { uri: uri_of(u[:path]), range: { start: at, end: at } }, message: u[:message] }
      end
      { range: { start:, end: start }, severity: 1, source: "declscope", code: finding.rule,
        message: finding.message, relatedInformation: related }
    end

    # Another client of the same server may have moved the shared analysis.
    def query = @query && @query.analysis.revision == @revision ? @query : refresh

    def refresh
      @query = @workspace.query(allow_errors: :stale)
      @revision = @query.analysis.revision
      @query
    end

    def hover(params)
      path, line, column = location(params)
      pairs = query.uses_at(path, line, column)
      text = if pairs.any?
               pairs.map { |use, site| query.explain_text(query.explain_use(use, site)) }.join("\n")
             elsif (site = query.declaration_at(path, line, column))
               query.scope_text(query.scope_of(site))
             end
      text && { contents: { kind: "markdown", value: "```text\n#{text}```" } }
    end

    def references(params)
      path, line, column = location(params)
      site = query.subject_at(path, line, column)
      return [] unless site

      site.uses.map do |use|
        start = position(use.file.path, use.line, use.column)
        { uri: uri_of(use.file.path), range: { start:, end: start } }
      end
    end

    def definition(params)
      query.subjects_at(*location(params)).map do |site|
        { uri: uri_of(site.file.path), range: range(site.file, site.decl.location) }
      end
    end

    def prepare_rename(params)
      path, line, column = location(params)
      site = query.subjects_at(path, line, column).first
      return unless site && site.decl.visibility == :private

      place = [site.decl, *site.uses].find do |written|
        written.file.path == path && written.line == line && (0..written.location.length).cover?(column - 1 - written.column)
      end
      place && { range: range(place.file, place.location), placeholder: site.decl.name }
    end

    def rename(params)
      # Without allow_errors, so that no edit relies on a file as it was before a syntax error.
      current = @workspace.query
      site = current.subjects_at(*location(params)).first or raise ArgumentError, "no private declaration here"
      changes = current.analysis.rename(site, params.fetch("newName")).group_by(&:file).to_h do |file, edits|
        [uri_of(file.path), edits.map do |edit|
          { range: { start: offset_position(file, edit.start), end: offset_position(file, edit.finish) }, newText: edit.text }
        end]
      end
      caution = current.analysis.rename_caution(site, params["newName"])
      write(jsonrpc: "2.0", method: "window/showMessage", params: { type: 2, message: "declscope: #{caution}" }) if caution
      { changes: }
    end

    def range(file, location)
      { start: offset_position(file, location.start_offset), end: offset_position(file, location.end_offset) }
    end

    # For each boundary finding in range, offer the narrowest admitting scope first, then shared.
    def code_actions(params)
      path = relative(params.dig("textDocument", "uri"))
      first, last = params.dig("range", "start", "line") + 1, params.dig("range", "end", "line") + 1
      query.analysis.diagnostics.select { |d| d.path == path && d.rule == Rule::BOUNDARY && d.line.between?(first, last) }
           .flat_map do |finding|
        site = finding.subject
        next [] if site.origin

        [site.needed, Scope::SHARED].uniq.map do |scope|
          edit = Fix.insert(site.decl, scope).first
          next unless edit

          at = offset_position(site.file, edit.start)
          { title: "Share #{site.decl.name} with # declscope:#{scope}", kind: "quickfix",
            isPreferred: scope == site.needed,
            edit: { changes: { uri_of(path) => [{ range: { start: at, end: at }, newText: edit.text }] } } }
        end.compact
      end
    end

    def location(params)
      path = relative(params.dig("textDocument", "uri"))
      line = params.dig("position", "line") + 1
      [path, line, byte_column(path, line, params.dig("position", "character")) + 1]
    end

    def content(path)
      query.source(path)&.content ||
        File.binread(File.join(@workspace.root, path))
    end

    # LSP position of a one-based line and zero-based byte column.
    def position(path, line, column)
      text = content(path).b.lines[line - 1].to_s.byteslice(0, column).to_s.force_encoding(Encoding::UTF_8)
      { line: line - 1, character: @utf8 ? column : text.encode(Encoding::UTF_16LE).bytesize / 2 }
    rescue EncodingError
      { line: line - 1, character: column }
    end

    def offset_position(file, offset)
      before = file.content.b.byteslice(0, offset)
      newline = before.rindex("\n")
      position(file.path, before.count("\n") + 1, offset - (newline ? newline + 1 : 0))
    end

    def byte_column(path, line, character)
      return character if @utf8

      text = content(path).lines[line - 1].to_s
      text.encode(Encoding::UTF_16LE).byteslice(0, character * 2).encode(Encoding::UTF_8).bytesize
    rescue EncodingError
      character
    end

    def relative(uri) = path_of(uri).delete_prefix(File.join(@workspace.root, ""))

    def path_of(uri)
      path = URI.decode_uri_component(URI.parse(uri).path)
      File.exist?(path) ? File.realpath(path) : File.join(File.realpath(File.dirname(path)), File.basename(path))
    rescue SystemCallError
      path
    end

    def uri_of(path)
      "file://#{File.join(@workspace.root, path).split('/').map { |part| URI.encode_uri_component(part) }.join('/')}"
    end

    def read
      length = nil
      while (line = @input.gets)
        line = line.chomp
        break if line.empty?

        length = Regexp.last_match(1).to_i if line =~ /\AContent-Length:\s*(\d+)/i
      end
      return unless length

      JSON.parse(@input.read(length))
    end

    def write(message)
      body = JSON.generate(message)
      @output.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
      @output.flush
    end
  end
end
