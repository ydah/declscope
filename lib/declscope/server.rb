# frozen_string_literal: true

require "digest"
require "json"
require "socket"
require "stringio"
require "tmpdir"

module Declscope
  # Keeps parsed projects in memory and runs CLI requests against them.
  # Requests and responses are single-line JSON-RPC 2.0 messages over a Unix socket.
  class Server
    # Commands the server never runs: they install files, serve other protocols or load the application.
    LOCAL = %w[skill server lsp mcp snapshot trace doctor].freeze

    def self.socket_path(root)
      dir = File.join(Dir.tmpdir, "declscope-#{Process.uid}")
      File.join(dir, "#{Digest::SHA256.hexdigest(File.realpath(root))[0, 16]}.sock")
    end

    # Run argv on a server for the project around the working directory.
    # Returns the exit status, or nil when no server answers.
    def self.forward(argv, root: Project.root, out: $stdout, err: $stderr)
      return if ENV["DECLSCOPE_SERVER"] == "0" || LOCAL.include?(argv.first)

      path = socket_path(root)
      return unless File.socket?(path)

      response = UNIXSocket.open(path) do |socket|
        socket.puts(JSON.generate(jsonrpc: "2.0", id: 1, method: "run", params: { argv:, cwd: Dir.pwd }))
        JSON.parse(socket.gets || "null")
      end
      result = response&.fetch("result", nil)
      return unless result

      out.write(result["stdout"])
      err.write(result["stderr"])
      result["status"]
    rescue SystemCallError, IOError, JSON::ParserError
      nil
    end

    def initialize(root)
      @root = File.realpath(root)
      @caches = Hash.new { |h, key| h[key] = {} }
    end

    def serve(ready: nil)
      path = Server.socket_path(@root)
      Dir.mkdir(File.dirname(path), 0o700) unless File.directory?(File.dirname(path))
      File.delete(path) if File.socket?(path)
      UNIXServer.open(path) do |server|
        File.chmod(0o600, path)
        ready&.call(path)
        loop do
          socket = server.accept
          begin
            line = socket.gets
            socket.puts(JSON.generate(handle(line))) if line
          ensure
            socket.close
          end
        end
      end
    ensure
      File.delete(path) if path && File.socket?(path)
    end

    def handle(line)
      request = JSON.parse(line)
      params = request.fetch("params")
      unless request["method"] == "run"
        return { jsonrpc: "2.0", id: request["id"], error: { code: -32_601, message: "unknown method" } }
      end

      { jsonrpc: "2.0", id: request["id"], result: run(params.fetch("argv"), params.fetch("cwd")) }
    rescue JSON::ParserError, KeyError => e
      { jsonrpc: "2.0", id: nil, error: { code: -32_700, message: e.message } }
    end

    private

    def run(argv, cwd)
      out, err = StringIO.new, StringIO.new
      stdout, stderr = $stdout, $stderr
      $stdout, $stderr = out, err
      status = Dir.chdir(cwd) { CLI.new(caches: @caches).run(argv.dup) }
      { status:, stdout: out.string, stderr: err.string }
    ensure
      $stdout, $stderr = stdout, stderr
    end
  end
end
