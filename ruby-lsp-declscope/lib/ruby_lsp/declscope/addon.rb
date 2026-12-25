# frozen_string_literal: true

require "ruby_lsp/addon"
require "declscope"
require "declscope/workspace"
require_relative "version"
require_relative "hover"

module RubyLsp
  module Declscope
    # Shows a declaration's scope and the uses that cross files when hovering a use.
    # Diagnostics stay with `declscope lsp` and RuboCop.
    class Addon < ::RubyLsp::Addon
      # Files besides Ruby sources that change results. Ruby LSP already watches **/*.rb.
      WATCHED = "{**/.declscope.yaml,**/.declscope.yml,**/.declscope-baseline.yaml,**/.declscope-baseline.yml," \
                "Gemfile.lock,gems.locked,tmp/declscope/*.json}"
      # Seconds that the first hover waits for an analysis. Ruby LSP answers nothing else meanwhile.
      WAIT = 1

      def activate(global_state, outgoing_queue)
        @workspace = ::Declscope::Workspace.new(root: global_state.workspace_path)
        @lock = Mutex.new
        return unless global_state.client_capabilities.supports_watching_files

        outgoing_queue << Request.register_watched_files("declscope-watcher", WATCHED, registration_id: "declscope-watcher")
      end

      def deactivate = nil
      def name = "declscope"
      def version = VERSION

      # The analysis is reused until a watched file changes.
      def workspace_did_change_watched_files(_changes)
        @lock.synchronize { @current = false }
      end

      # nil while a large project is being analyzed, or if it cannot be.
      def query
        analysis, wait = @lock.synchronize do
          next [@analysis, 0] if @current

          @current = true
          @analysis = Thread.new(@analysis) do |last|
            # Both use the same workspace.
            last&.join
            analyze
          end
          [@analysis, WAIT]
        end
        analysis.value if analysis.join(wait)
      end

      def create_hover_listener(response_builder, _node_context, dispatcher)
        Hover.new(self, response_builder, dispatcher)
      end

      private

      # An error here would also end the hover of Ruby LSP itself. A file with a syntax error stays
      # as it last was without one.
      def analyze
        @workspace.query(allow_errors: :stale)
      rescue ::Declscope::Error, ArgumentError, SystemCallError => e
        $stderr.puts "declscope: #{e.message}"
        nil
      end
    end
  end
end
