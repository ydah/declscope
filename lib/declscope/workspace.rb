# frozen_string_literal: true

require_relative "../declscope"
require_relative "query"

module Declscope
  # A project kept in memory between analyses. Unchanged files are neither read nor parsed again.
  class Workspace
    attr_reader :root

    def initialize(root: Project.root, config: nil, tests: true)
      @root = File.realpath(root)
      @config, @tests = config, tests
      @cache = {}
      @overlay = {}
    end

    # Analyze unsaved content in place of the file on disk, by project-relative path.
    def open(path, content) = @overlay[path] = content
    def close(path) = @overlay.delete(path)

    def project = Project.new(root:, config: @config, tests: @tests, cache: @cache, overlay: @overlay.dup)

    def analysis(fixes: :directives)
      analysis = Analysis.new(project, fixes:)
      analysis.verify
      analysis
    end

    def query = Query.new(analysis)
  end
end
