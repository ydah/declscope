# frozen_string_literal: true

require_relative "../declscope"

begin
  require "mcp"
rescue LoadError
  raise Declscope::Error, "declscope mcp needs the mcp gem: add gem \"mcp\" to the Gemfile"
end
require "json"
require_relative "answers"
require_relative "client"

module Declscope
  # An MCP server whose tools only read. A running declscope server answers them, else this process does.
  module MCPServer
    LOCATION = {
      path: { type: "string", description: "File path, relative to the project root or absolute" },
      line: { type: "integer", description: "One-based line" },
      column: { type: "integer", description: "One-based byte column. Optional" },
      declaration: { type: "string", description: "Instead of path and line, the declaration as findings name it, such as User#token" }
    }.freeze
    TOOLS = {
      "scope_of" => ["The scope of the declaration at a location, where it comes from, and up to 20 uses with their evidence",
                     LOCATION, []],
      "can_use" => ["Whether a file may use the declaration at a location, and the directive that would allow it",
                    LOCATION.merge(from: { type: "string", description: "The file that would use it, which need not exist yet" }), %w[from]],
      "uses_of" => ["Up to 200 uses of the declaration at a location, with evidence and whether its scope admits them",
                    LOCATION, []],
      "check" => ["Diagnostics at the files or reached from them, with proposed directive edits as diffs. " \
                  "unused lists private declarations in the files that nothing refers to or reads. " \
                  "notChecked lists paths that are no source of the project",
                  { files: { type: "array", items: { type: "string" }, minItems: 1, description: "Files or directories" } }, %w[files]],
      "contract" => ["The file's private declarations, who shares them, and the private declarations of other files it uses",
                     LOCATION.slice(:path), %w[path]]
    }.freeze
    READ_ONLY = { read_only_hint: true, destructive_hint: false, idempotent_hint: true }.freeze

    module_function

    def serve(root)
      server = MCP::Server.new(name: "declscope", version: VERSION, tools: tools(Workspace.new(root:)),
                               instructions: "Ask before writing code that calls a private method, reads an instance " \
                                             "variable or uses a constant from another file. Run check after editing. " \
                                             "Answers do not cover the files in leftOut, which have errors.")
      MCP::Server::Transports::StdioTransport.new(server).open
    end

    def tools(workspace)
      TOOLS.map do |name, (description, properties, required)|
        MCP::Tool.define(name:, description:, annotations: READ_ONLY, input_schema: { properties:, required: }) do |server_context:, **args|
          data = Client.answer(workspace.root, name, args) || Answers.call(workspace, name, args)
          MCP::Tool::Response.new([{ type: "text", text: JSON.generate(data) }])
        rescue ArgumentError, Error, SystemCallError => e
          MCP::Tool::Response.new([{ type: "text", text: Declscope.reason(e) }], error: true)
        end
      end
    end
  end
end
