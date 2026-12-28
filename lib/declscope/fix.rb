# frozen_string_literal: true

module Declscope
  Edit = Data.define(:file, :start, :finish, :text)

  module Fix
    module_function

    def insert(site, scope)
      offset = site.anchor.start_offset
      start = offset - site.anchor.start_column
      start = Source::BOM.bytesize if start.zero? && site.file.content.b.start_with?(Source::BOM)
      # A comment would end the statement that a backslash continues.
      return [] if continued?(site.file.content, start)

      # The directive binds to the whole line, so it goes above even if the declaration starts later.
      indent = site.file.content.byteslice(start...offset)[/\A[ \t]*/]
      newline = site.file.content.include?("\r\n") ? "\r\n" : "\n"
      [Edit.new(site.file, start, start, "#{indent}# declscope:#{scope}#{newline}")]
    end

    # Whether the line before the offset ends in a backslash outside a comment.
    def continued?(content, offset)
      content.byteslice([offset - 3, 0].max...offset).b.match?(/\\\r?\n\z/n) &&
        !content.byteslice(0, offset).b.lines.last.match?(/\A\s*#/n)
    end

    def remove(file, directive)
      loc = directive.location
      start = loc.start_offset
      first = start - loc.start_column
      finish = loc.end_offset
      before = file.content.byteslice(first...start)
      if before.strip.empty?
        start = first
        finish += file.content.byteslice(finish, 2)[/\A\r?\n/].to_s.bytesize
      else
        start -= before[/[ \t]*\z/].bytesize
        # The comment includes the first half of a CRLF.
        finish -= 1 if loc.slice(file.content).end_with?("\r")
      end
      [Edit.new(file, start, finish, "")]
    end

    def rename(subject, index, reserved)
      decl = subject.decl
      return [] unless decl.visibility == :private && subject.uses.all?(&:static?)
      return [] unless decl.name.match?(/\A@{0,2}[a-zA-Z_[^\x00-\x7F]][\w[^\x00-\x7F]]*[!?]?\z/)

      prefix = decl.kind == :constant ? subject.namespace.upcase : subject.namespace
      name = decl.name.sub(/\A@*/) { |sigil| "#{sigil}#{prefix}_" }
      return [] unless index.renamable?(decl, name) && reserved.add?(name)

      replace(subject, index, name) || []
    end

    # Edits that write name wherever the declaration is written, or nil if one place spells it otherwise.
    def replace(subject, index, name)
      references = [subject.decl, *subject.uses].map { |site| [site.file, site.location] }
      references.concat(index.visibility_sites(subject.decl)).map do |file, loc|
        return unless loc.slice(file.content) == subject.decl.name

        Edit.new(file, loc.start_offset, loc.end_offset, name)
      end.uniq
    end

    def changes(findings) = merge(findings.flat_map(&:edits))

    # The new content of each file that edits touch.
    def merge(edits)
      edits.uniq.group_by(&:file).to_h do |file, group|
        content = file.content.dup
        limit = content.bytesize
        group.sort_by(&:start).reverse_each do |edit|
          raise Error, "overlapping edits in #{file.path}" if edit.finish > limit

          content.bytesplice(edit.start...edit.finish, edit.text)
          limit = edit.start
        end
        [file, content]
      end
    end

    CONTEXT = 3

    # A unified diff that git apply and patch accept.
    def diff(file, edits)
      lines = file.content.lines
      starts = lines.each_with_object([0]) { |line, all| all << all.last + line.bytesize }
      updated = edits.uniq.group_by { |edit| starts.bsearch_index { |start| start > edit.start } - 1 }.to_h do |number, group|
        text = lines[number].dup
        group.sort_by(&:start).reverse_each do |edit|
          text.bytesplice((edit.start - starts[number])...(edit.finish - starts[number]), edit.text)
        end
        [number, text]
      end
      # A tab ends a name that has a space.
      name = "#{file.path}#{"\t" if file.path.include?(" ")}"
      delta = 0
      hunks = updated.keys.sort.slice_when { |a, b| b - a > 2 * CONTEXT }.map do |group|
        first = [group.first - CONTEXT, 0].max
        range = first..[group.last + CONTEXT, lines.size - 1].min
        body = range.flat_map { |number| changed(lines[number], updated.fetch(number, lines[number])) }
        size = body.count { |sign, _| sign != "-" }
        header = "@@ -#{first + 1},#{range.size} +#{first + delta + (size.zero? ? 0 : 1)},#{size} @@\n"
        delta += size - range.size
        header + body.map { |sign, line| "#{sign}#{line}#{"\n\\ No newline at end of file\n" unless line.end_with?("\n")}" }.join
      end
      "--- a/#{name}\n+++ b/#{name}\n#{hunks.join}"
    end

    # The lines of a diff that turn old into new, each with its sign.
    def changed(old, new)
      return new.delete_suffix(old).lines.map { |line| ["+", line] } << [" ", old] if new == old || new.end_with?("\n#{old}")

      [["-", old], *new.lines.map { |line| ["+", line] }]
    end
  end
end
