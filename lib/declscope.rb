# frozen_string_literal: true

require "digest"
require_relative "declscope/version"
require_relative "declscope/project"
require_relative "declscope/index"
require_relative "declscope/analysis"

module Declscope
  class Error < StandardError; end
  # Files have syntax errors. The message has a line for each.
  class ParseError < Error; end

  # What went wrong, without the C function that Ruby names in system errors.
  def self.reason(error) = error.message.sub(/ @ \w+ - /, ": ")

  # Write a file at once, so that nobody sees half of it and a failure leaves it as it was.
  def self.replace(path, text)
    require "tempfile"
    path = File.realpath(path) if File.exist?(path)
    mode = File.exist?(path) ? File.stat(path).mode & 0o777 : 0o666 & ~File.umask
    Tempfile.create(".declscope", File.dirname(path)) do |temp|
      temp.binmode
      temp.write(text)
      temp.chmod(mode)
      temp.close
      File.rename(temp.path, path)
    end
  rescue SystemCallError => e
    # Ruby names the temporary file.
    raise e.class, path
  end

  Result = Data.define(:checksum, :sources, :findings)
  Diagnostic = Data.define(:line, :column, :rule, :message, :edit)
  DirectiveEdit = Data.define(:start, :finish, :text)

  def self.analyze(root: Project.root)
    project = Project.new(root:)
    digest = Digest::SHA256.new
    # Lockfiles choose knowledge packs, and evidence files refine the index.
    inputs = (%w[Gemfile.lock gems.locked] + [Evidence::SNAPSHOT, Evidence::TRACE])
             .map { |name| File.join(project.root, name) }.select { |path| File.file?(path) }
    (project.paths.sort + inputs).each { |path| digest << path << "\0" << Digest::SHA256.file(path).digest }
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
