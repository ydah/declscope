# frozen_string_literal: true

require "json"
require "digest"

module Declscope
  # Renders findings in the formats the CLI prints.
  module Report
    FORMATS = %w[text json github sarif gitlab rdjson].freeze
    JSON_VERSION = 1
    DESCRIPTIONS = {
      Rule::BOUNDARY => "A declaration is used from a namespace its scope does not admit",
      Rule::QUALIFY => "A declaration name does not include its namespace",
      Rule::SURPLUS => "A scope is wider than its uses need",
      Rule::UNUSED => "A directive has no effect",
      Rule::DIRECTIVE => "A directive is malformed or misplaced",
      Rule::FILTER => "A filter cancels another filter",
      Rule::OVERPUBLIC => "A public method has no callers outside its owner",
      Rule::UNREFERENCED => "Nothing refers to a private declaration"
    }.freeze

    module_function

    def render(format, findings, sources = {})
      case format
      when "json" then JSON.generate(version: JSON_VERSION, findings: findings.map(&:as_json))
      when "github" then findings.map { |d| github(d) }.join("\n")
      when "sarif" then JSON.pretty_generate(sarif(findings))
      when "gitlab" then JSON.pretty_generate(findings.map { |d| gitlab(d) })
      when "rdjson" then JSON.generate(rdjson(findings, sources))
      else text(findings)
      end
    end

    # The finding with paths from a directory above the project.
    def below(dir, finding)
      finding.dup.tap do |moved|
        moved.path = File.join(dir, finding.path)
        moved.related = finding.related.map { |use| use.merge(path: File.join(dir, use[:path])) }
      end
    end

    # The finding with columns that count characters instead of bytes. The block returns the lines of a path.
    def in_characters(finding)
      column = ->(path, line, byte) { (yield(path)[line - 1] || "").byteslice(0, byte - 1).length + 1 }
      finding.dup.tap do |moved|
        moved.column = column.call(finding.path, finding.line, finding.column)
        moved.related = finding.related.map { |use| use.merge(column: column.call(*use.values_at(:path, :line, :column))) }
      end
    end

    def text(findings)
      findings.map do |d|
        lines = ["#{d.path}:#{d.line}:#{d.column}: #{d.message}"]
        d.related.group_by { |u| u[:path] }.each_value { |uses| lines << uses_in_file(uses) }
        lines.join("\n")
      end.join("\n")
    end

    def uses_in_file(uses)
      first = uses.first
      others = uses.map { |u| u[:line] }.uniq - [first[:line]]
      also = ", also at line#{"s" if others.size > 1} #{others.join(", ")}" unless others.empty?
      "#{first[:path]}:#{first[:line]}:#{first[:column]}: \t#{first[:message]}#{also}"
    end

    def github(d)
      path = escape(d.path).gsub(",", "%2C").gsub(":", "%3A")
      "::error file=#{path},line=#{d.line},col=#{d.column},title=#{d.rule}::#{escape(d.message)}"
    end

    def escape(text)
      text.gsub("%", "%25").gsub("\r", "%0D").gsub("\n", "%0A")
    end

    def region(path, line, column)
      uri = path.gsub(%r{[^/]+}) { |name| URI.encode_uri_component(name) }
      { artifactLocation: { uri: }, region: { startLine: line, startColumn: column } }
    end

    def sarif(findings)
      require "uri"
      rules = findings.map(&:rule).uniq.sort.map do |id|
        { id:, shortDescription: { text: DESCRIPTIONS.fetch(id, id) } }
      end
      results = findings.map do |d|
        { ruleId: d.rule, level: "error", message: { text: d.message },
          locations: [{ physicalLocation: region(d.path, d.line, d.column) }],
          relatedLocations: d.related.each_with_index.map do |u, i|
            { id: i, message: { text: u[:message] }, physicalLocation: region(u[:path], u[:line], u[:column]) }
          end,
          partialFingerprints: { declscope: fingerprint(d) } }
      end
      { "$schema": "https://json.schemastore.org/sarif-2.1.0.json", version: "2.1.0",
        runs: [{ tool: { driver: { name: "declscope", version: VERSION,
                                   informationUri: "https://github.com/ydah/declscope", rules: } },
                 columnKind: "unicodeCodePoints", results: }] }
    end

    def gitlab(d)
      { description: d.message, check_name: d.rule, fingerprint: fingerprint(d), severity: "major",
        location: { path: d.path, lines: { begin: d.line } } }
    end

    def rdjson(findings, sources)
      diagnostics = findings.map do |d|
        diagnostic = { message: d.message, severity: "ERROR", code: { value: d.rule },
                       location: { path: d.path, range: { start: { line: d.line, column: d.column } } } }
        # A suggestion can only be about the file of the finding, and part of a fix may break the code.
        edits = d.edits.all? { |edit| edit.file.path == d.path } ? d.edits.uniq.sort_by(&:start) : []
        suggestions = edits.slice_when { |a, b| a.finish != b.start }.map do |part|
          content = sources.fetch(d.path, part.first.file.content)
          { range: { start: position(content, part.first.start), end: position(content, part.last.finish) }, text: part.map(&:text).join }
        end
        diagnostic[:suggestions] = suggestions unless suggestions.empty?
        diagnostic
      end
      { source: { name: "declscope", url: "https://github.com/ydah/declscope" }, diagnostics: }
    end

    # One-based line and byte column of a byte offset.
    def position(content, offset)
      before = content.b.byteslice(0, offset)
      newline = before.rindex("\n")
      { line: before.count("\n") + 1, column: offset - (newline ? newline + 1 : 0) + 1 }
    end

    def fingerprint(d) = Digest::SHA256.hexdigest(JSON.generate(d.signature))[0, 32]
  end
end
