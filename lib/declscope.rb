# frozen_string_literal: true

require "digest"
require_relative "declscope/version"
require_relative "declscope/project"
require_relative "declscope/index"
require_relative "declscope/analysis"

module Declscope
  class Error < StandardError; end

  Result = Data.define(:checksum, :sources, :findings)
  Diagnostic = Data.define(:line, :column, :rule, :message, :edit)
  DirectiveEdit = Data.define(:start, :finish, :text)

  def self.analyze(root: Project.root)
    project = Project.new(root:)
    digest = Digest::SHA256.new
    project.paths.sort.each { |path| digest << path << "\0" << Digest::SHA256.file(path).digest }
    sources = project.sources.to_h { |file| [File.join(project.root, file.path), file.content] }

    analysis = Analysis.new(project, fixes: :directives)
    analysis.verify
    findings = analysis.diagnostics.group_by { |d| File.join(project.root, d.path) }
    findings.transform_values! do |group|
      group.map do |d|
        edit = d.edits.first
        local = DirectiveEdit.new(edit.start, edit.finish, edit.text) if edit
        Diagnostic.new(d.line, d.column, d.rule, d.message, local)
      end
    end
    Result.new(digest.hexdigest, sources, findings)
  end
end
