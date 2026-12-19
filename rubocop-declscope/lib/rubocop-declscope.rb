# frozen_string_literal: true

require "declscope"
require "digest"
require "lint_roller"
require "rubocop"

module RuboCop
  module Declscope
    class Plugin < LintRoller::Plugin
      def about
        LintRoller::About.new(name: "rubocop-declscope", version: "0.1.0",
                              homepage: "https://github.com/ydah/declscope",
                              description: "Report declscope diagnostics in RuboCop")
      end

      def supported?(context) = context.engine == :rubocop

      def rules(_context)
        LintRoller::Rules.new(type: :path, config_format: :rubocop,
                              value: Pathname.new(__dir__).join("../config/default.yml"))
      end
    end

    class Snapshot
      attr_reader :checksum, :findings, :sources

      def initialize
        project = ::Declscope::Project.new
        digest = Digest::SHA256.new
        project.paths.sort.each { |path| digest << path << "\0" << Digest::SHA256.file(path).digest }
        @checksum = digest.hexdigest
        @sources = project.sources.to_h { |source| [File.join(project.root, source.path), source.content] }
        analysis = ::Declscope::Analysis.new(project)
        analysis.verify(analysis.diagnostics.select { |finding| directive_edit(finding) })
        @findings = analysis.diagnostics.group_by do |finding|
          File.join(project.root, finding.path)
        end
      end

      def directive_edit(finding)
        return unless finding.edits.one?

        edit = finding.edits.first
        edit if edit.file.path == finding.path && (edit.text.empty? || edit.start == edit.finish)
      end
    end
  end

  module Cop
    module Declscope
      class Scope < Base
        extend AutoCorrector

        # RuboCop shares the options object across files but creates fresh cops.
        def self.snapshot(options)
          unless @options.equal?(options)
            @snapshot = RuboCop::Declscope::Snapshot.new
            @options = options
          end
          @snapshot
        end

        def external_dependency_checksum = self.class.snapshot(@options).checksum

        def on_new_investigation
          snapshot = self.class.snapshot(@options)
          path = File.expand_path(processed_source.file_path)
          source = snapshot.sources[path]
          return unless source && source.gsub("\r\n", "\n") == processed_source.buffer.source

          snapshot.findings.fetch(path, []).each do |finding|
            line = processed_source.buffer.line_range(finding.line)
            start = line.begin_pos + line.source.byteslice(0, finding.column - 1).length
            range = Parser::Source::Range.new(processed_source.buffer, start, [start + 1, line.end_pos].min)
            message = "[#{finding.rule}] #{finding.message}"
            edit = snapshot.directive_edit(finding)
            unless edit
              add_offense(range, message:)
              next
            end

            add_offense(range, message:) do |corrector|
              first = source.byteslice(0, edit.start).gsub("\r\n", "\n").length
              last = source.byteslice(0, edit.finish).gsub("\r\n", "\n").length
              corrector.replace(Parser::Source::Range.new(processed_source.buffer, first, last), edit.text.gsub("\r\n", "\n"))
            end
          end
        end
      end
    end
  end
end
