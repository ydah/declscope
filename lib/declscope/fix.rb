# frozen_string_literal: true

module Declscope
  Edit = Data.define(:file, :start, :finish, :text)

  module Fix
    module_function

    def insert(site, scope)
      offset = site.anchor.start_offset
      start = offset - site.anchor.start_column
      start = Source::BOM.bytesize if start.zero? && site.file.content.b.start_with?(Source::BOM)
      # The directive binds to the whole line, so it goes above even if the declaration starts later.
      indent = site.file.content.byteslice(start...offset)[/\A[ \t]*/]
      newline = site.file.content.include?("\r\n") ? "\r\n" : "\n"
      [Edit.new(site.file, start, start, "#{indent}# declscope:#{scope}#{newline}")]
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
      end
      [Edit.new(file, start, finish, "")]
    end

    def rename(subject, index, reserved)
      decl = subject.decl
      return [] unless decl.visibility == :private && subject.uses.all?(&:static?)
      return [] unless decl.name.match?(/\A@{0,2}[a-zA-Z_]\w*[!?]?\z/)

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

    def diff(file, edits)
      lines = file.content.lines
      out = +"--- a/#{file.path}\n+++ b/#{file.path}\n"
      delta = 0
      edits.uniq.group_by { |edit| file.content.byteslice(0...edit.start).count("\n") }.sort.each do |line, group|
        old = lines.fetch(line)
        updated = old.dup
        offset = lines.take(line).sum(&:bytesize)
        group.sort_by(&:start).reverse_each do |edit|
          updated.bytesplice((edit.start - offset)...(edit.finish - offset), edit.text)
        end
        out << "@@ -#{line + 1},1 +#{line + 1 + delta - (updated.empty? ? 1 : 0)},#{updated.lines.size} @@\n"
        [["-", old], ["+", updated]].each do |prefix, content|
          content.each_line do |part|
            out << prefix << part
            out << "\n\\ No newline at end of file\n" unless part.end_with?("\n")
          end
        end
        delta += updated.lines.size - 1
      end
      out
    end
  end
end
