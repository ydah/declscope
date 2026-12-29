# frozen_string_literal: true

require "open3"
require "pathname"
require "set"
require "stringio"
require_relative "project"

module Declscope
  # Lines changed since a git revision, by project-relative path, and what the files were.
  class Changes
    ALL = :all
    SOURCES = [*Project::RUBY_FILES, *Project::TEMPLATES].freeze
    private_constant :SOURCES

    def initialize(root, revision)
      raise ArgumentError, "--since: bad revision '#{revision}'" if revision.start_with?("-")

      top = git(root, "rev-parse", "--show-toplevel").strip
      @prefix = Pathname.new(File.realpath(root)).relative_path_from(File.realpath(top.force_encoding(Encoding::UTF_8))).to_s
      @root, @from = root, fork(root, revision)
      @lines = Hash.new { |h, k| h[k] = Set.new }
      path = nil
      git(root, "diff", "--unified=0", "--inter-hunk-context=0", "--no-color", "--no-ext-diff", "--no-textconv", "--text",
          "--no-renames", "--submodule=diff", "--src-prefix=a/", "--dst-prefix=b/", @from, "--", ".").each_line do |line|
        case line
        # Git ends a name that has a space with a tab, and quotes one that has a quote or a backslash.
        when %r{\A\+\+\+ (?:b/(.*?)\t?|"b/(.*)"\t?|/dev/null)$}
          name = Regexp.last_match(1) || Regexp.last_match(2)&.gsub(/\\(["\\])/, '\1')
          path = name && relative(name)
        when /\A@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/
          next unless path

          start, count = Regexp.last_match(1).to_i, (Regexp.last_match(2) || "1").to_i
          # A pure deletion can expose the line after it, such as a declaration losing its directive.
          range = count.zero? ? (start..start + 1) : (start...start + count)
          @lines[path].merge(range)
        end
      end
      git(root, "ls-files", "--others", "--exclude-standard", "-z", "--", ".").split("\0").each do |name|
        @lines[name.force_encoding(Encoding::UTF_8)] = ALL
      end
    end

    # Whether a file of a kind that the analysis reads changed, with those that were deleted.
    def relevant? = names.any? { |name| ["", ".yaml", ".yml", *SOURCES].include?(File.extname(name)) }

    # The configurations that changed, of which only the given one counts if there is one.
    def configs(given)
      names.select { |name| given ? File.identical?(File.join(@root, name), given) : %w[.declscope.yaml .declscope.yml].include?(File.basename(name)) }
    end

    def touched?(path, line)
      lines = @lines.fetch(path, nil)
      lines == ALL || lines&.include?(line) || false
    end

    # The contents that changed files had, by path. A new file had none.
    def before
      files = @lines.select { |_, lines| lines == ALL }.transform_values { "" }
      raw = git(@root, "diff", "--raw", "-z", "--no-abbrev", "--no-ext-diff", "--no-renames", @from, "--", ".")
      blobs = raw.split("\0").each_slice(2).to_h { |status, path| [relative(path), status.split.values_at(0, 2)] }
      files.merge!(blobs.transform_values { "" })
      blobs = blobs.select { |path, (mode, _)| mode.start_with?(":100") && (File.extname(path).empty? || SOURCES.include?(File.extname(path))) }
      out = StringIO.new(git(@root, "cat-file", "--batch", stdin_data: blobs.map { |_, (_, blob)| "#{blob}\n" }.join))
      blobs.each_key do |path|
        size = out.gets.split.last.to_i
        files[path] = out.read(size)
        out.getc
      end
      files
    end

    # A finding is new if its own line or any related use changed.
    def touches?(finding)
      touched?(finding.path, finding.line) || finding.related.any? { |u| touched?(u[:path], u[:line]) }
    end

    # The finding at the use that changed, if its declaration did not. Reviews show only findings at changed lines.
    def place(finding)
      return finding if touched?(finding.path, finding.line)

      use = finding.related.find { |u| touched?(u[:path], u[:line]) } or return finding
      finding.dup.tap do |moved|
        moved.path, moved.line, moved.column = use.values_at(:path, :line, :column)
        moved.message = "#{finding.message}. Declared at #{finding.path}:#{finding.line}"
        moved.edits = []
      end
    end

    private

    def names
      @names ||= git(@root, "diff", "--name-only", "-z", "--no-ext-diff", "--no-renames", @from, "--", ".").split("\0").map { |name| relative(name) } | @lines.keys
    end

    # Where the current branch left the revision, whose own later changes are not the branch's. An older revision
    # is that point itself. A range, or a history without such a point, is taken as it is.
    def fork(root, revision)
      out, _, status = Open3.capture3("git", "-C", root, "merge-base", revision, "HEAD")
      status.success? ? out.strip : revision
    end

    def relative(path)
      path = path.dup.force_encoding(Encoding::UTF_8)
      @prefix == "." ? path : path.delete_prefix("#{@prefix}/")
    end

    # The output as bytes, since a changed file may be an image.
    def git(root, *args, **)
      out, err, status = Open3.capture3("git", "-C", root, "-c", "core.quotePath=false", "-c", "diff.relative=false",
                                        "-c", "diff.context=0", *args, binmode: true, **)
      return out if status.success?

      shallow = args.first != "rev-parse" && git(root, "rev-parse", "--is-shallow-repository").strip == "true"
      hint = "\nThis clone lacks older commits. Fetch more of them, such as fetch-depth: 2 for --since HEAD^ in GitHub Actions" if shallow
      raise ArgumentError, "--since: #{err.force_encoding(Encoding::UTF_8).scrub.strip}#{hint}"
    end
  end
end
