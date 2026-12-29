# frozen_string_literal: true

require "json"
require "stringio"
require_relative "cli"
require_relative "client"
require_relative "workspace"

module Declscope
  # Keeps projects in memory for the CLI, editors and agents.
  # A connection starts with a single-line JSON-RPC 2.0 request over a Unix socket. After "lsp" it
  # carries the language server protocol.
  class Server
    def initialize(root)
      @root = File.realpath(root)
      @workspaces = {}
      @lock = Mutex.new
    end

    def serve(ready: nil)
      raise Error, "server needs Unix sockets, which this Ruby does not have" unless defined?(UNIXServer)

      socket = Client.socket_path(@root)
      raise Error, "a server already runs for #{@root}" if running?(socket)

      path = socket
      Dir.mkdir(File.dirname(path), 0o700) unless File.directory?(File.dirname(path))
      File.delete(path) if File.socket?(path)
      UNIXServer.open(path) do |server|
        File.chmod(0o600, path)
        ready&.call(path)
        loop { Thread.new(server.accept) { |socket| converse(socket) } }
      end
    ensure
      File.delete(path) if path && File.socket?(path)
    end

    def handle(line)
      request = JSON.parse(line)
      params = request.fetch("params")
      # An older or newer client analyzes by itself rather than mixing versions.
      return failure(request["id"], -32_000, "this server runs #{VERSION}") if params.fetch("version", VERSION) != VERSION

      result = case request["method"]
               when "run" then run(params.fetch("argv"), params.fetch("cwd"))
               when "answer" then answer(params)
               when "lsp" then {}
               else return failure(request["id"], -32_601, "unknown method")
               end
      { jsonrpc: "2.0", id: request["id"], result: }
    rescue JSON::ParserError, KeyError => e
      failure(nil, -32_700, e.message)
    end

    private

    # A server that was killed leaves its socket, which refuses connections.
    def running?(path)
      File.socket?(path) && UNIXSocket.open(path) { true }
    rescue Errno::ENOENT, Errno::ECONNREFUSED
      false
    end

    def failure(id, code, message) = { jsonrpc: "2.0", id:, error: { code:, message: } }

    def converse(socket)
      line = socket.gets or return
      response = handle(line)
      socket.puts(JSON.generate(response))
      return unless response[:result] && JSON.parse(line)["method"] == "lsp"

      require_relative "lsp"
      LSP.new(input: socket, output: socket, lock: @lock, workspaces: ->(root) { workspace(root).session }).run
    rescue SystemCallError, IOError
      nil
    ensure
      socket.close
    end

    def workspace(root, config = nil, tests = true)
      @workspaces[[root, config, tests]] ||= Workspace.new(root:, config:, tests:)
    end

    def answer(params)
      require_relative "answers"
      @lock.synchronize do
        data = Answers.call(workspace(params.fetch("root")), params.fetch("name"),
                            params.fetch("arguments").transform_keys(&:to_sym))
        { data: }
      end
    rescue ArgumentError, Error => e
      { error: e.message }
    end

    # Commands print to the process's standard streams, so they run one at a time.
    def run(argv, cwd)
      @lock.synchronize do
        out, err = StringIO.new, StringIO.new
        stdout, stderr = $stdout, $stderr
        $stdout, $stderr = out, err
        status = Dir.chdir(cwd) { CLI.new(workspaces: method(:workspace)).run(argv.dup) }
        { status:, stdout: out.string, stderr: err.string }
      ensure
        $stdout, $stderr = stdout, stderr
      end
    end
  end
end
