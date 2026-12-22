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

    # Analyze unsaved content in place of the file on disk, by project-relative path.
    def open(path, content) = @overlay[path] = content
    def close(path) = @overlay.delete(path)

    def project(allow_errors: false)
      Project.new(root:, config: @config, tests: @tests, allow_errors:, cache: @cache, overlay: @overlay.dup)
    end

    # The analysis with the given options. The next call moves the same object to the next state.
    def analyze(project, **options)
      analysis = @analyses[options]
      return analysis.update(project) if analysis

      @analyses[options] = Analysis.new(project, **options)
    end

    def analysis(fixes: :directives) = analyze(project, fixes:).tap(&:verify)
    def query = Query.new(analysis)
  end
end
