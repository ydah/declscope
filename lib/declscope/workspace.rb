# frozen_string_literal: true

require_relative "../declscope"
require_relative "query"

module Declscope
  # A project kept in memory between analyses. A new analysis reads, resolves and checks only
  # what changed since the last one, and equals an analysis from scratch.
  class Workspace
    attr_reader :root

    def initialize(root: Project.root, config: nil, tests: true)
      @root = File.realpath(root)
      @config, @tests = config, tests
      @cache = {}
      @overlay = {}
      @analyses = {}
    end

    # A workspace with its own unsaved contents that shares everything else.
    def session = dup.tap { |copy| copy.overlay = {} }

    # Analyze unsaved content in place of the file on disk, by project-relative path.
    def open(path, content) = @overlay[path] = content
    def close(path) = @overlay.delete(path)
    def open?(path) = @overlay.key?(path)

    # The content of a file as it is now, or nil if it is gone.
    def text(path)
      @overlay.fetch(path) { File.binread(File.join(root, path)) }
    rescue SystemCallError
      nil
    end

    def project(allow_errors: false)
      Project.new(root:, config: @config, tests: @tests, allow_errors:, cache: @cache, overlay: @overlay.dup)
    end

    # The analysis with the given options. Reports and questions use the same one, and the next call
    # moves it to the next state. Other options are rare and start afresh.
    def analyze(project, baseline: true, fixes: :directives, shrink: false, dead: false)
      fixes = :directives if fixes == true && project.sources.none? { |file| file.config.dig("rules", "naming", "fix") }
      return Analysis.new(project, baseline:, fixes:, shrink:, dead:) unless baseline && fixes == :directives && !shrink && !dead

      @analyses[:reports] = @analyses[:reports]&.update(project) || Analysis.new(project, fixes:)
    end

    def analysis(...) = analyze(project(...)).tap(&:verify)
    def query(...) = Query.new(analysis(...))

    protected

    attr_writer :overlay
  end
end
