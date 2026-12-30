# frozen_string_literal: true

require "json"
require "uri"
require_relative "workspace"

module Declscope
  # A language server over stdio: diagnostics, scope code actions, hover, definitions, references and
  # renames of private declarations.
  class LSP
    # Files whose changes outside the editor change results.
    WATCHED = ["**/*{#{(Project::RUBY_FILES + Project::TEMPLATES).join(',')}}", "**/{Gemfile,Rakefile}", "**/{bin,exe}/*",
               "**/.declscope*.{yaml,yml}", "**/{Gemfile.lock,gems.locked}", "**/tmp/declscope/*.json"].freeze

    FIX_ALL = "source.fixAll.declscope"
    # The tag of a diagnostic about unused code, which editors show faded.
    UNNECESSARY = 1
    # With more changes than this, as after a branch switch, a look at all files takes less time.
    MANY = 20
    # Seconds without a message before a search for unused declarations, which takes longer than the rest.
    PAUSE = 0.5
    private_constant :MANY, :PAUSE

    # workspaces: returns a workspace for a root. lock: held while handling a message, for a
    # workspace that shares its state.
    def initialize(input: $stdin, output: $stdout, workspaces: ->(root) { Workspace.new(root:) }, lock: Mutex.new)
      @input, @output, @workspaces, @lock = input, output, workspaces, lock
      @published = {}
      @edits = {}
      @lines = {}
      @unused = []
    end

    def run
      while (message = read)
        response = @lock.synchronize { handle(message) }
        write(response) if response
        break if message["method"] == "exit"

        @lock.synchronize { publish } if @outdated && !@input.wait_readable(0)
        @lock.synchronize { search } if @unsearched && !@input.wait_readable(PAUSE)
      end
    end

    def handle(message)
      @lines.clear
      id, method, params = message.values_at("id", "method", "params")
      return id && { jsonrpc: "2.0", id:, result: nil } if foreign?(params&.dig("textDocument", "uri"))

      result = case method
               when "initialize" then initialize_server(params)
               when "initialized" then return watch
               when nil
                 @watches = false if message["error"]
                 return
               when "$/cancelRequest", "exit" then return
               when "textDocument/didSave" then return reread([params["textDocument"]])
               when "workspace/didChangeWatchedFiles"
                 changes = params["changes"]
                 return changes.size.between?(1, MANY) ? reread(changes) : outdate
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
    rescue StandardError => e
      log(e)
      { jsonrpc: "2.0", id:, error: { code: -32_603, message: Declscope.reason(e) } } if id
    end

    # Send the diagnostics of each file where they changed.
    def publish
      @outdated = false
      attempt do
        refresh
        @unused = still_unused
        send_changes(query.analysis)
        @unsearched = @fades
      end
    end

    # Publish the unused declarations too. Any may be used by a gem if none is locked.
    def search
      @unsearched = false
      attempt do
        @unused = Packs.lockfile(@workspace.root).empty? ? [] : query.analysis.dead
        send_changes(query.analysis)
      end
    end

    private

    def attempt
      yield
      @trouble = nil
    rescue StandardError => e
      log(e)
      show(1, Declscope.reason(e)) unless @trouble == e.message
      @trouble = e.message
    end

    # The unused declarations as they are now, without those that the changes gave a use.
    def still_unused
      analysis = query.analysis
      analysis.dead(@unused.map(&:subject).filter_map do |old|
        analysis.sites_in(old.file.path).find { |site| site.label == old.label && site.idle? == old.idle? }
      end)
    end

    # A failure must not end the session. Editors keep what goes to standard error.
    def log(error)
      return if [Error, ArgumentError, SystemCallError].any? { |expected| error.is_a?(expected) }

      $stderr.puts error.full_message(highlight: false)
    rescue Errno::EPIPE
      # An editor that does not read the log may still have questions.
    end

    # Analyze again before the next answer, and publish once no more messages are waiting.
    # The files on disk need another look unless only the text of path changed and the client watches them.
    def outdate(path = nil, text = nil)
      @query = nil
      text && @watches ? @edits[path] = text : @project = nil
      @outdated = true
      nil
    end

    # The content of the documents on disk changed. What the client has open counts instead of its file.
    def reread(documents)
      paths = documents.map { |document| relative(document["uri"]) }
      paths.each { |path| outdate(path, @workspace.text(path)) unless @watches && @workspace.open?(path) }
      nil
    end

    def watch
      return unless @watches

      watchers = WATCHED.map { |pattern| { globPattern: pattern } }
      write(jsonrpc: "2.0", id: "watch", method: "client/registerCapability", params: { registrations: [
              { id: "watch", method: "workspace/didChangeWatchedFiles", registerOptions: { watchers: } }
            ] })
      nil
    end

    def show(type, message)
      write(jsonrpc: "2.0", method: "window/showMessage", params: { type:, message: "declscope: #{message}" })
    end

    def initialize_server(params)
      uri = params["rootUri"] || (params["workspaceFolders"] || []).first&.fetch("uri")
      root = uri ? path_of(uri) : params["rootPath"] || Project.root
      @workspace = @workspaces.call(File.realpath(root))
      encodings = params.dig("capabilities", "general", "positionEncodings") || []
      @utf8 = encodings.include?("utf-8")
      @watches = params.dig("capabilities", "workspace", "didChangeWatchedFiles", "dynamicRegistration")
      @confirms = params.dig("capabilities", "textDocument", "rename", "honorsChangeAnnotations") &&
                  params.dig("capabilities", "workspace", "workspaceEdit", "documentChanges")
      @fades = params.dig("capabilities", "textDocument", "publishDiagnostics", "tagSupport", "valueSet")&.include?(UNNECESSARY)
      @versions = {}
      { capabilities: { positionEncoding: @utf8 ? "utf-8" : "utf-16",
                        textDocumentSync: { openClose: true, change: 1, save: true },
                        hoverProvider: true, codeActionProvider: { codeActionKinds: ["quickfix", FIX_ALL] },
                        referencesProvider: true, definitionProvider: true,
                        renameProvider: { prepareProvider: true } },
        serverInfo: { name: "declscope", version: VERSION } }
    end

    def document(method, params)
      path = relative(params.dig("textDocument", "uri"))
      @versions[path] = params.dig("textDocument", "version")
      if method == "textDocument/didClose"
        @workspace.close(path)
        text = @workspace.text(path)
      else
        text = @workspace.open(path, method == "textDocument/didOpen" ? params.dig("textDocument", "text") : params["contentChanges"].last.fetch("text"))
      end
      outdate(path, text)
    end

    # Positions are worked out only for findings that changed or lie in changed files.
    def send_changes(analysis)
      @lines.clear
      groups = Hash.new { |hash, path| hash[path] = [] }
      [*analysis.diagnostics, *@unused].each do |finding|
        groups[finding.path] << [finding]
        finding.related.each { |use| groups[use[:path]] << [finding, use] unless use[:path] == finding.path }
      end
      (@published.keys - groups.keys).each { |path| notify(path, []) }
      @published = groups.to_h do |path, items|
        state = items.map { |finding, use| use ? state_of_use(finding, use) : state_of(finding) }
        before, sent = @published[path]
        next [path, [before, sent]] if before == state

        diagnostics = items.map { |finding, use| use ? use_diagnostic(finding, use) : diagnostic(finding) }
        notify(path, diagnostics) unless sent == diagnostics
        [path, [state, diagnostics]]
      end
    end

    # What a diagnostic is made from. A file stays the same object until it changes.
    def state_of(finding)
      files = [finding.path, *finding.related.map { |use| use[:path] }].uniq
      [finding.line, finding.column, finding.rule, finding.message, finding.related, files.map { |path| query.source(path) }]
    end

    def state_of_use(finding, use)
      [use[:line], use[:column], finding.line, finding.column, use_message(finding), query.source(use[:path]), query.source(finding.path)]
    end

    def use_message(finding) = "#{finding.subject.label} is #{finding.subject.scope} to #{finding.path}"

    def notify(path, diagnostics)
      write(jsonrpc: "2.0", method: "textDocument/publishDiagnostics",
            params: { uri: uri_of(path), diagnostics: })
    end

    def diagnostic(finding)
      return { range: token(finding.path, finding.line, finding.column), severity: 4, tags: [UNNECESSARY], source: "declscope", code: finding.rule, message: finding.message } if finding.rule == Rule::UNREFERENCED

      related = finding.related.map { |use| { location: place(use[:path], use[:line], use[:column]), message: use[:message] } }
      { range: token(finding.path, finding.line, finding.column), severity: 1, source: "declscope", code: finding.rule,
        message: finding.message, relatedInformation: related }
    end

    # Points out a use in another file than the declaration, where the finding is.
    def use_diagnostic(finding, use)
      { range: token(use[:path], use[:line], use[:column]), severity: 3, source: "declscope", code: finding.rule,
        message: use_message(finding),
        relatedInformation: [{ location: place(finding.path, finding.line, finding.column), message: "declared here" }] }
    end

    def place(path, line, column) = { uri: uri_of(path), range: token(path, line, column) }

    # The range of the name or comment at a one-based line and column.
    def token(path, line, column)
      rest = lines(path)[line - 1].to_s.byteslice(column - 1..).to_s
      length = rest[/\A(?:#[^\r\n]*|[:@$]*[\w\x80-\xff]+[!?]?|\[\]?=?|[-+*\/%&|^<>=~!]+)/n].to_s.bytesize
      { start: position(path, line, column - 1), end: position(path, line, column - 1 + length) }
    end

    # Another client of the same server may have moved the shared analysis.
    def query = @query && @query.analysis.revision == @revision ? @query : refresh

    def refresh
      project = @edits.reduce(@project) { |current, (path, text)| current&.edited(path, text) }
      @project = nil
      project ||= @workspace.project(allow_errors: :stale)
      @query = Query.new(@workspace.analyze(project))
      @edits.clear
      @project = project if @watches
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

      written = params.dig("context", "includeDeclaration") ? [site.decl, *site.uses] : site.uses
      written.map { |at| { uri: uri_of(at.file.path), range: range(at.file, at.location) } }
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
      analysis, name = current.analysis, params.fetch("newName")
      begin
        result = { changes: text_edits(analysis.rename(site, name)) }
      rescue Analysis::Doubt
        raise unless @confirms

        result = confirmed(analysis.rename(site, name, force: true), analysis.index, site.decl)
      end
      caution = analysis.rename_caution(site, name)
      show(2, caution) if caution
      result
    end

    # Edits that the editor shows with the places to check, and applies once someone agrees.
    def confirmed(edits, index, decl)
      places = index.suspects(decl).to_a
      listed = [*places.first(20), *("#{places.size - 20} more" if places.size > 20),
                *("names that code in #{decl.owner} or a related module computes" if index.computed?(decl))]
      documents = edits.group_by(&:file).map do |file, group|
        { textDocument: { uri: uri_of(file.path), version: @versions[file.path] },
          edits: text_edits(group).values.first.map { |edit| edit.merge(annotationId: "doubt") } }
      end
      { documentChanges: documents, changeAnnotations: {
        doubt: { label: "Other code may also refer to #{decl.name}", needsConfirmation: true, description: "Check #{listed.join(", ")}" }
      } }
    end

    def range(file, location)
      { start: offset_position(file, location.start_offset), end: offset_position(file, location.end_offset) }
    end

    # For the findings declared or used in range.
    def code_actions(params)
      path = relative(params.dig("textDocument", "uri"))
      only = params.dig("context", "only")
      asked = ->(kind) { only.any? { |wanted| wanted.empty? || "#{kind}.".start_with?("#{wanted}.") } }
      [*(quick_fixes(path, params) if only.nil? || asked.call("quickfix")), *(fix_all(path) if only && asked.call(FIX_ALL))].compact
    end

    # Every fix in one file but those that admit a use, which someone should decide on.
    def fix_all(path)
      verify
      edits = query.analysis.diagnostics.select { |d| d.path == path && d.rule != Rule::BOUNDARY }.flat_map(&:edits).uniq
      return [] if edits.empty? || edits.any? { |edit| edit.file.path != path }

      [action("Fix all declscope findings but crossings", edits, kind: FIX_ALL)]
    end

    def quick_fixes(path, params)
      lines = params.dig("range", "start", "line") + 1..params.dig("range", "end", "line") + 1
      findings = query.analysis.diagnostics.select do |d|
        (d.path == path && lines.cover?(d.line)) || d.related.any? { |use| use[:path] == path && lines.cover?(use[:line]) }
      end
      verify if findings.any? { |finding| finding.rule != Rule::BOUNDARY && finding.edits.any? }
      unused = still_unused.select { |finding| finding.path == path && lines.cover?(finding.line) }
      findings.flat_map { |finding| finding.rule == Rule::BOUNDARY ? sharing(finding.subject) : fixes(finding) } + unused.flat_map { |finding| removal(finding) }
    end

    def removal(finding)
      query.analysis.remove([finding])
      finding.edits.empty? ? [] : [action("Remove #{finding.subject.label}", finding.edits)]
    end

    # Drop the edits that would cause other findings, once for each set of findings.
    def verify
      analysis = query.analysis
      analysis.verify unless @verified.equal?(analysis.diagnostics)
      @verified = analysis.diagnostics
    end

    # The narrowest admitting scope first, then shared.
    def sharing(site)
      return [] if site.origin

      [site.needed, Scope::SHARED].uniq.flat_map do |scope|
        Fix.insert(site, scope).select { |edit| comment?(edit) }.map do |edit|
          action("Share #{site.key} with # declscope:#{scope}", [edit], isPreferred: scope == site.needed)
        end
      end
    end

    # Whether the text is a comment there. In a heredoc it would be part of the string.
    def comment?(edit)
      inserted = edit.start...(edit.start + edit.text.bytesize)
      Prism.parse_comments(Fix.merge([edit]).values.first).any? { |comment| inserted.cover?(comment.location.start_offset) }
    end

    def fixes(finding)
      return [] if finding.edits.empty?

      text = finding.edits.first.text.strip
      [action(text.empty? ? "Remove the #{finding.rule} directive" : "Add #{text}", finding.edits, isPreferred: true)]
    end

    # nil if the places are not those in the text as it is now, as in a file with a syntax error.
    def action(title, edits, kind: "quickfix", **options)
      return unless edits.map(&:file).uniq.all? { |file| @workspace.text(file.path)&.b == file.content.b }

      { title:, kind:, **options, edit: { changes: text_edits(edits) } }
    end

    def text_edits(edits)
      edits.group_by(&:file).to_h do |file, group|
        [uri_of(file.path), group.map do |edit|
          { range: { start: offset_position(file, edit.start), end: offset_position(file, edit.finish) }, newText: edit.text }
        end]
      end
    end

    def location(params)
      path = relative(params.dig("textDocument", "uri"))
      line = params.dig("position", "line") + 1
      [path, line, byte_column(path, line, params.dig("position", "character")) + 1]
    end

    def content(path)
      query.source(path)&.content || File.binread(File.join(@workspace.root, path))
    rescue Errno::ENOENT
      # Deleted, or not saved yet and of no interest here.
      ""
    end

    # The lines of a file as bytes, kept while one message is handled.
    def lines(path) = @lines[path] ||= content(path).b.lines

    # LSP position of a one-based line and zero-based byte column.
    def position(path, line, column)
      text = lines(path)[line - 1].to_s.byteslice(0, column).to_s.force_encoding(content(path).encoding)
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

    # Files outside the project. Unsaved files and older versions of a file have schemes of their own.
    def foreign?(uri) = uri && (!uri.start_with?("file:") || relative(uri).match?(Source::ROOT))

    def relative(uri) = path_of(uri).delete_prefix(File.join(@workspace.root, ""))

    def path_of(uri)
      path = URI.decode_uri_component(uri.sub(%r{\Afile:(?://[^/]*)?}, "")[/\A[^?#]*/])
      path = path.sub(%r{\A/(?=[A-Za-z]:/)}, "") # On Windows it is /C:/.
      File.exist?(path) ? File.realpath(path) : File.join(File.realpath(File.dirname(path)), File.basename(path))
    rescue SystemCallError
      path
    end

    def uri_of(path)
      "file:///#{File.join(@workspace.root, path).delete_prefix('/').split('/').map { |part| URI.encode_uri_component(part) }.join('/')}"
    end

    def read
      length = nil
      while (line = @input.gets)
        line = line.chomp
        break if line.empty?

        length = Regexp.last_match(1).to_i if line =~ /\AContent-Length:\s*(\d+)/i
      end
      return unless length

      message = JSON.parse(@input.read(length))
      message.is_a?(Hash) ? message : {}
    rescue JSON::ParserError
      {}
    end

    def write(message)
      body = JSON.generate(message)
      @output.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
      @output.flush
    end
  end
end
