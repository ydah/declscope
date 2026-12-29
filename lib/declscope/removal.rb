# frozen_string_literal: true

require "prism"

module Declscope
  # Edits that take unused methods out of their files, with the comments above them, and the assignments
  # of unused variables. A method stays when code around it may need it, or when a method that uses it stays.
  # A variable stays when one of its assignments does more than set it.
  class Removal
    # Calls without a block that say nothing about the method below them.
    PLAIN = %i[private protected public module_function private_class_method private_constant public_class_method
               include extend prepend attr_reader attr_writer attr_accessor require require_relative].freeze
    # Comments that also speak of the code below the method.
    SWITCHES = /rubocop:|standard:|steep:|:nocov:|@!/
    # Values that take no other code to compute.
    HARMLESS = [Prism::NilNode, Prism::TrueNode, Prism::FalseNode, Prism::SelfNode, Prism::IntegerNode, Prism::FloatNode, Prism::StringNode,
                Prism::SymbolNode, Prism::ArrayNode, Prism::HashNode, Prism::AssocNode, Prism::LocalVariableReadNode,
                Prism::InstanceVariableReadNode, Prism::ClassVariableReadNode].freeze
    # Native code may need an object that only an unread variable keeps from being collected.
    NATIVE = /\b(?:FFI|Fiddle)\b/
    # A comment on a line of its own.
    COMMENT = /\A\s*#/
    private_constant :PLAIN, :SWITCHES, :HARMLESS, :NATIVE, :COMMENT

    def initialize(analysis)
      @analysis, @index = analysis, analysis.index
      @lines = Hash.new { |all, file| all[file] = file.content.lines }
      @bodies = Hash.new { |all, file| all[file] = bodies(file) }
      @starts = {}
    end

    # Give each finding about a method or variable that can go the edits that take it out.
    # Returns why the others stay, by finding.
    def propose(findings)
      # One about a directive has no declaration.
      spans = findings.select(&:subject).to_h { |finding| [finding, spans(finding.subject)] }.compare_by_identity
      kept, spans = spans.partition { |_, places| places.is_a?(String) }.map { |part| part.to_h.compare_by_identity }
      loop do
        keep_needed(spans, kept)
        taken = Hash.new { |all, file| all[file] = Set.new }
        spans.each { |finding, places| finding.edits = places.flat_map { |file, *span| edits(file, span, taken[file]) } }
        paths = changed(spans.keys)
        return kept if paths.empty?

        # Give up the edits to these files only, or every edit if they had none.
        spans.each_key { |finding| finding.edits = [] }
        odd = spans.select { |_, places| places.any? { |file, *| paths.include?(file.path) } }
        odd = spans if odd.empty?
        odd.each_key { |finding| kept[finding] = "without it other declarations would change" }
        spans = spans.reject { |finding, _| kept.key?(finding) }
      end
    end

    private

    # Move what a declaration that stays uses from spans to kept.
    def keep_needed(spans, kept)
      loop do
        gone = spans.keys.map(&:subject)
        needed = spans.keys.reject do |finding|
          finding.subject.uses.all? { |use| use.via == :write || gone.any? { |other| other.holds?(use) } }
        end
        return if needed.empty?

        needed.each do |finding|
          spans.delete(finding)
          kept[finding] = "code that stays uses it"
        end
      end
    end

    # Where the declaration is written, as spans, or why it stays.
    def spans(subject)
      decl = subject.decl
      case decl.kind
      when :method then span(decl).then { |span| span.is_a?(String) ? span : [span] }
      when :ivar, :cvar
        places = [decl, *subject.uses.select { |use| use.via == :write }].map { |site| assignment(site.file, site.location.start_offset) }
        places.find { |place| place.is_a?(String) } || places.uniq
      else "it is a constant"
      end
    end

    # The file and lines of an assignment, as span gives those of a method, or why it stays.
    def assignment(file, offset)
      node, _, opening = @bodies[file][offset]
      return "an assignment does more than store a literal or another variable" unless node
      return "an assignment shares a line with other code" unless alone?(node, @lines[file])
      return "native code may need the object" if file.content.match?(NATIVE)

      first = node.location.start_line - 1
      # It may also speak of the lines below.
      return "an assignment has a comment above" if first.positive? && @lines[file][first - 1].match?(COMMENT)

      [file, first, node.location.end_line - 1, opening]
    end

    # The file, the first and last line of a method and the comments above it, counted from zero, and the line
    # where the module's body opens, or why the method stays.
    def span(decl)
      return "another call names it" unless @index.visibility_sites(decl).empty?

      file, lines = decl.file, @lines[decl.file]
      node, before, opening = @bodies[file][decl.start.start_offset]
      return "it is not a def right in a class, module or file" unless node
      return "it shares a line with other code or defines more" unless alone?(node, lines)

      first = node.location.start_line - 1
      # Those at the top of a file are about the file.
      first -= 1 while (before || decl.owner != "Object") && lines[first - 1].match?(COMMENT) && !lines[first - 1].match?(SWITCHES)
      bound?(before, first, lines) ? "the call above may be about it" : [file, first, node.location.end_line - 1, opening]
    end

    # The methods right in the body of a module or a file, and assignments there or in a method that does not
    # return them, by offset, each with the statement before it and the line of the first one.
    def bodies(file)
      found = {}
      Source.parse(file.content).value.breadth_first_search do |node|
        method = node.is_a?(Prism::DefNode)
        body = node.is_a?(Prism::ProgramNode) ? node.statements : (node.body if method || module?(node))
        next unless body.is_a?(Prism::StatementsNode)

        body.body.each_with_index do |child, i|
          next unless assignment?(child) ? !method || node.name == :initialize || child != body.body.last : method?(child)

          found[child.location.start_offset] = [child, (body.body[i - 1] if i.positive?), body.location.start_line - 1]
        end
        false
      end
      found
    end

    def module?(node) = [Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].include?(node.class)

    def assignment?(node) = (node.is_a?(Prism::InstanceVariableWriteNode) || node.is_a?(Prism::ClassVariableWriteNode)) && harmless?(node.value)

    def harmless?(node) = HARMLESS.include?(node.class) && node.compact_child_nodes.all? { |child| harmless?(child) }

    # def name, or private def name.
    def method?(node)
      node.is_a?(Prism::DefNode) ||
        (node.is_a?(Prism::CallNode) && node.receiver.nil? && PLAIN.include?(node.name) && node.arguments&.arguments&.one? && node.arguments.arguments.first.is_a?(Prism::DefNode))
    end

    # Whether nothing else is on the lines of the statement, all of it is, and it defines nothing else.
    def alone?(node, lines)
      from, to = node.location.start_line - 1, node.location.end_line - 1
      return false unless lines[from].byteslice(0, node.location.start_column).strip.empty?
      return false unless lines[to].byteslice(node.location.end_column..).match?(/\A\s*(?:#.*)?\Z/)

      method = node.is_a?(Prism::CallNode) ? node.arguments.arguments.first : node
      node.breadth_first_search do |part|
        # The text of a heredoc may go on below.
        (part.is_a?(Prism::DefNode) && part != method) || part.is_a?(Prism::SingletonClassNode) || (part.respond_to?(:closing_loc) && part.closing_loc && part.closing_loc.end_offset > node.location.end_offset)
      end.nil?
    end

    # Whether the statement before may be about the method, as sig { void } or memoize is.
    def bound?(before, first, lines)
      return false unless before.is_a?(Prism::CallNode) && before.receiver.nil? && !method?(before)

      !before.block.nil? || (!PLAIN.include?(before.name) && before.location.end_line == first && !lines[first].strip.empty?)
    end

    # One edit for each line, with an empty one that would be left next to another or at an end.
    # taken: the lines of the file that go with the methods before.
    def edits(file, span, taken)
      first, last, opening = span
      lines = @lines[file]
      blank = ->(at) { lines[at]&.strip&.empty? }
      gone = [*first..last]
      above = first - 1
      above -= 1 while taken.include?(above)
      opens = above < opening && (above.negative? || !lines[above].match?(COMMENT))
      if blank.(last + 1) && (opens || blank.(above))
        gone << last + 1
      elsif blank.(above) && lines[last + 1]&.match?(/\A\s*end\b/)
        gone << above
      end
      taken.merge(gone)
      starts = @starts[file] ||= lines.each_with_object([0]) { |line, all| all << all.last + line.bytesize }
      gone.map { |at| Edit.new(file, starts[at], starts[at + 1], "") }
    end

    # The paths of files where another method or module is no longer as it was after the edits.
    def changed(findings)
      return [] if findings.empty?

      gone = findings.to_set { |finding| finding.subject.decl }.compare_by_identity
      left = names(@index.declarations.reject { |decl| gone.include?(decl) })
      after = names(@analysis.applied(Fix.changes(findings)).index.declarations)
      (left.keys | after.keys).reject { |path| left[path] == after[path] }
    rescue Error
      [nil]
    end

    def names(declarations)
      declarations.select { |decl| %i[method constant].include?(decl.kind) }.group_by { |decl| decl.file.path }
                  .transform_values { |own| own.map { |decl| [decl.owner, decl.level, decl.name, decl.visibility] }.tally }
    end
  end
end
