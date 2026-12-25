# frozen_string_literal: true

require "digest"
require "json"
require "socket"
require "tmpdir"
require_relative "version"

module Declscope
  # Talks to a running Server. It loads without the analyzer, so a command that a server answers
  # starts quickly.
  module Client
    # Commands the server never runs: they install files, serve other protocols or load the application.
    LOCAL = %w[skill server lsp mcp snapshot trace doctor].freeze

    class << self
      # The nearest enclosing directory with a Gemfile in the same git repository, else the working directory.
      def root
        dir = Dir.pwd
        until File.file?(File.join(dir, "Gemfile")) || File.file?(File.join(dir, "gems.rb"))
          parent = File.dirname(dir)
          return Dir.pwd if parent == dir || File.exist?(File.join(dir, ".git"))

          dir = parent
        end
        dir
      end

      def socket_path(root)
        dir = File.join(Dir.tmpdir, "declscope-#{Process.uid}")
        File.join(dir, "#{Digest::SHA256.hexdigest(File.realpath(root))[0, 16]}.sock")
      end

      # Run argv on a server for the project around the working directory.
      # Returns the exit status, or nil when no server answers.
      def forward(argv, root: Client.root, out: $stdout, err: $stderr)
        return if LOCAL.include?(argv.first)

        result = request(root, "run", { argv:, cwd: Dir.pwd })
        return unless result

        out.write(result["stdout"])
        err.write(result["stderr"])
        result["status"]
      end

      # Ask a running server one of Answers. Returns nil when no server answers.
      def answer(root, name, arguments)
        result = request(root, "answer", { root:, name:, arguments: })
        return unless result
        raise ArgumentError, result["error"] if result["error"]

        result["data"]
      end

      # Let a running server speak the language server protocol with input and output until either ends.
      # Returns nil when no server answers.
      def attach(input: $stdin, output: $stdout, root: Client.root)
        connect(root, "lsp", {}) do |socket, _|
          Thread.new do
            IO.copy_stream(input, socket)
            socket.close_write
          rescue SystemCallError, IOError
            nil
          end
          IO.copy_stream(socket, output)
          true
        end
      end

      private

      def request(root, method, params) = connect(root, method, params) { |_, result| result }

      def connect(root, method, params)
        path = socket_path(root)
        # Others can write to the directory for temporary files, so trust only a socket of this user.
        return if ENV["DECLSCOPE_SERVER"] == "0" || !File.socket?(path) || !File.owned?(path)

        UNIXSocket.open(path) do |socket|
          socket.puts(JSON.generate(jsonrpc: "2.0", id: 1, method:, params: params.merge(version: VERSION)))
          result = JSON.parse(socket.gets || "null")&.fetch("result", nil)
          result && yield(socket, result)
        end
      rescue SystemCallError, IOError, JSON::ParserError
        nil
      end
    end
  end
end
