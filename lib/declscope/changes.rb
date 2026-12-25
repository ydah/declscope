# frozen_string_literal: true

require "open3"
require "pathname"
require "set"

module Declscope
  # Lines changed since a git revision, by project-relative path.
  class Changes
    ALL = :all

    def initialize(root, revision)
      raise ArgumentError, "--since: bad revision '#{revision}'" if revision.start_with?("-")

      top = git(root, "rev-parse", "--show-toplevel").strip
      @prefix = Pathname.new(File.realpath(root)).relative_path_from(File.realpath(top.force_encoding(Encoding::UTF_8))).to_s
      @lines = Hash.new { |h, k| h[k] = Set.new }
      path = nil
      git(root, "diff", "--unified=0", "--inter-hunk-context=0", "--no-color", "--no-ext-diff", "--no-textconv", "--text",
          "--no-renames", "--src-prefix=a/", "--dst-prefix=b/", fork(root, revision), "--", ".").each_line do |line|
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

    def touched?(path, line)
      lines = @lines.fetch(path, nil)
      lines == ALL || lines&.include?(line) || false
    end

    # A finding is new if its own line or any related use changed.
    def touches?(finding)
      touched?(finding.path, finding.line) || finding.related.any? { |u| touched?(u[:path], u[:line]) }
    end

    private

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
    def git(root, *args)
      out, err, status = Open3.capture3("git", "-C", root, "-c", "core.quotePath=false", *args, binmode: true)
      raise ArgumentError, "--since: #{err.force_encoding(Encoding::UTF_8).scrub.strip}" unless status.success?

      out
    end
  end
end
