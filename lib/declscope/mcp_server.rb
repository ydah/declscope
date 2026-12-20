# frozen_string_literal: true

require_relative "../declscope"

begin
  require "mcp"
rescue LoadError
  raise Declscope::Error, "declscope mcp needs the mcp gem: add gem \"mcp\" to the Gemfile"
end
require "json"
require_relative "workspace"
require_relative "report"

module Declscope
  # An MCP server whose tools only read. Fixes come back as proposed diffs for the agent to apply.
  module MCPServer
    LOCATION = {
      path: { type: "string", description: "File path, relative to the project root or absolute" },
      line: { type: "integer", description: "One-based line" },
      column: { type: "integer", description: "One-based byte column. Optional" }
    }.freeze
    READ_ONLY = { read_only_hint: true, destructive_hint: false, idempotent_hint: true }.freeze

    module_function

    def server(workspace)
      MCP::Server.new(name: "declscope", version: VERSION, tools: tools(workspace),
                      instructions: "Ask before writing code that calls a private method, reads an instance " \
                                    "variable or uses a constant from another file. Run check after editing.")
    end

    def serve(workspace)
      MCP::Server::Transports::StdioTransport.new(server(workspace)).open
    end

    def tools(workspace)
      [
        tool(workspace, "scope_of", "The scope of the declaration at a location, where it comes from, and every use " \
                         "with its evidence", LOCATION, %i[path line]) do |query, args|
          query.scope_of(site(query, workspace, args))
        end,
        tool(workspace, "can_use", "Whether a file may use the declaration at a location, and the directive that would " \
                        "allow it", LOCATION.merge(from: { type: "string", description: "The file that would use it" }),
             %i[path line from]) do |query, args|
          query.can_use(site(query, workspace, args), relative(workspace, args[:from]))
        end,
        tool(workspace, "uses_of", "Every use of the declaration at a location, with evidence and whether its scope admits it",
             LOCATION, %i[path line]) do |query, args|
          query.scope_of(site(query, workspace, args)).slice(:declaration, :scope, :uses)
        end,
        tool(workspace, "check", "Diagnostics at the files or reached from them, with proposed directive edits as diffs",
             { files: { type: "array", items: { type: "string" } } }, %i[files]) do |query, args|
          check(query, args[:files].map { |file| relative(workspace, file) })
        end,
        tool(workspace, "contract", "The file's private declarations, who shares them, and the private declarations " \
                         "of other files it uses", LOCATION.slice(:path), %i[path]) do |query, args|
          contract = query.contract(relative(workspace, args[:path]))
          contract.merge(summary: query.contract_text(contract))
        end
      ]
    end

    def tool(workspace, name, description, properties, required, &answer)
      MCP::Tool.define(name:, description:, annotations: READ_ONLY,
                       input_schema: { properties:, required: required.map(&:to_s) }) do |server_context:, **args|
        data = begin
          answer.call(workspace.query, args)
        rescue ArgumentError, Error => e
          return MCP::Tool::Response.new([{ type: "text", text: e.message }], error: true)
        end
        MCP::Tool::Response.new([{ type: "text", text: JSON.pretty_generate(data) }])
      end
    end

    def site(query, workspace, args)
      path = relative(workspace, args.fetch(:path))
      query.declaration_at(path, args.fetch(:line), args[:column]) ||
        query.uses_at(path, args.fetch(:line), args[:column]).first&.last ||
        raise(ArgumentError, "no declaration or use at #{path}:#{args[:line]}")
    end

    def relative(workspace, path)
      File.expand_path(path, workspace.root).delete_prefix(File.join(workspace.root, ""))
    end

    def check(query, files)
      findings = query.analysis.diagnostics.select do |d|
        files.include?(d.path) || d.related.any? { |u| files.include?(u[:path]) }
      end
      edits = findings.flat_map(&:edits).group_by(&:file).map { |file, group| Fix.diff(file, group) }.join
      { version: Report::JSON_VERSION, findings: findings.map(&:as_json), proposedDiff: edits }
    end
  end
end
