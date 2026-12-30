# frozen_string_literal: true

require_relative "workspace"
require_relative "report"

module Declscope
  # The read-only questions agents ask about a project. Fixes come back as proposed diffs.
  module Answers
    NAMES = %w[scope_of can_use uses_of check contract].freeze

    module_function

    # arguments: path, line and column of a location or the name of a declaration, from, or files, by symbol.
    # Raises ArgumentError for a question the project cannot answer.
    # Files with a syntax error are left out and listed, unless the question is about one.
    def call(workspace, name, arguments)
      query = workspace.query(allow_errors: :file)
      left_out = query.analysis.project.skipped
      relative = ->(path) { Project.relative(path, workspace.root) }
      reason = left_out.values_at(*arguments.values_at(:path, :from).compact.map(&relative)).compact.first
      raise ArgumentError, reason if reason

      data = reply(workspace, query, relative, name, arguments)
      left_out.empty? ? data : data.merge(leftOut: left_out.values)
    end

    def reply(workspace, query, relative, name, arguments)
      case name
      when "scope_of" then first_uses(query.scope_of(site(query, relative, arguments)), 20)
      when "uses_of" then first_uses(query.scope_of(site(query, relative, arguments)).slice(:declaration, :scope, :uses), 200)
      when "can_use"
        from = relative.call(arguments.fetch(:from))
        # A file that is yet to be written is asked about as an empty one.
        query = workspace.session.tap { |own| own.open(from, "") }.query(allow_errors: :file) unless query.source(from) || File.exist?(File.join(workspace.root, from))
        query.can_use(site(query, relative, arguments), from)
      when "check" then check(query, arguments.fetch(:files).to_h { |path| [path, relative.call(path)] })
      when "contract"
        contract = query.contract(relative.call(arguments.fetch(:path)))
        contract.merge(summary: query.contract_text(contract))
      else raise ArgumentError, "unknown question #{name}"
      end
    end

    def site(query, relative, arguments)
      return query.named(arguments[:declaration]) if arguments[:declaration]
      raise ArgumentError, "give a path and line, or a declaration" unless arguments[:path] && arguments[:line]

      path = relative.call(arguments.fetch(:path))
      query.subject_at(path, arguments.fetch(:line), arguments[:column]) ||
        raise(ArgumentError, "no declaration or use at #{path}:#{arguments[:line]}")
    end

    # paths: files and directories as asked for, with their project-relative paths. notChecked lists those without
    # a source, for which an empty list of findings would mislead. unused lists what an edit may have left behind.
    def check(query, paths)
      sources = query.analysis.sources.map(&:path)
      found = paths.transform_values { |path| sources.select { |file| path == "." || file == path || file.start_with?("#{path}/") } }
      files = found.values.flatten.to_set
      unknown = found.select { |_, own| own.empty? }.keys
      findings = query.analysis.diagnostics.select do |d|
        files.include?(d.path) || d.related.any? { |u| files.include?(u[:path]) }
      end
      edits = findings.flat_map(&:edits).group_by(&:file).map { |file, group| Fix.diff(file, group) }.join
      data = { version: Report::JSON_VERSION, findings: findings.map { |d| brief(d.as_json, files) }, proposedDiff: edits }
      data[:notChecked] = unknown if unknown.any?
      unused = query.analysis.dead.select { |d| files.include?(d.path) }
      return data if unused.empty?

      data[:moreUnused] = unused.size - 20 if unused.size > 20
      data.merge(unused: unused.first(20).map { |d| "#{d.path}:#{d.line}:#{d.column}: #{d.message}" })
    end

    # Uses that the scope does not admit come first.
    def first_uses(data, limit)
      uses = data[:uses].partition { |use| !use[:admitted] }.flatten(1)
      more = uses.size - limit
      more.positive? ? data.merge(uses: uses.first(limit), moreUses: more) : data.merge(uses:)
    end

    # A declaration may have hundreds of uses. Keep 20 in each of the files and one in every other file.
    def brief(finding, files)
      kept = finding[:related].group_by { |use| use[:path] }.flat_map { |path, uses| uses.first(files.include?(path) ? 20 : 1) }
      more = finding[:related].size - kept.size
      more.zero? ? finding : finding.merge(related: kept, moreUses: more)
    end
  end
end
