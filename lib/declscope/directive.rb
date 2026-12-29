# frozen_string_literal: true

require "pathname"
require_relative "rule"
require_relative "scope"

module Declscope
  Directive = Data.define(:name, :argument, :rules, :location, :reason) do
    def self.scope?(name) = name.match?(/\A(?:private|shared(?:\(.*\))?)\z/)
    def scope = Directive.scope?(name) ? Scope.parse(name) : nil
  end

  class Directive::Binder
    MALFORMED = "malformed declscope directive: write it as # declscope:name"

    attr_reader :errors, :directives, :bindings, :identity

    def initialize(source, first)
      @source = source
      @first = first
      @directives = Hash.new([].freeze)
      @errors = []
      @bindings = {}
      source.result.comments.each do |comment|
        location = comment.location
        text = location.slice
        next unless text.include?("declscope:")

        if comment.is_a?(Prism::EmbDocComment)
          text.each_line.with_index(location.start_line) do |line, number|
            errors << [number, MALFORMED] if line.match?(/\A\s*#?\s*declscope:/)
          end
        elsif text.match?(/\A#\s*declscope:/)
          bind(location, text)
        end
      end
    end

    private

    def bind(location, text)
      line = location.start_line
      body, _, reason = text.partition(" -- ")
      match = /\A# declscope:([a-z]+(?:\(.*?\))?)(?:\s+(.*))?\z/.match(body.rstrip)
      name, argument = match&.captures
      target = target_line(location, name)
      bindings[line] = target
      return errors << [line, MALFORMED] unless match

      argument = argument.to_s.strip
      rules = name == "ignore" ? argument.split(",", -1).map(&:strip) : []
      directive = Directive.new(name, argument, rules, Location.from(location), reason.empty? ? nil : reason)
      group = directives[target]
      problem = validate(directive, line) || conflict(directive, group)
      if problem
        errors << [line, problem]
      elsif target && !declaration_at?(target)
        errors << [line, "misplaced declscope:#{name}: no declaration here for it to bind to"]
      else
        @identity = namespace_identity(directive) if %w[core namespace].include?(name)
        directives[target] = group + [directive]
      end
    end

    def target_line(location, name)
      line = location.start_line
      return if line < @first && %w[namespace core].include?(name)
      return line unless location.start_line_slice.b.delete_prefix(Source::BOM).strip.empty?

      @lines ||= @source.content.lines
      line += 1 while @lines[line]&.lstrip&.start_with?("#")
      return if line < @first && (@lines[line].nil? || @lines[line].strip.empty?)

      line + 1
    end

    # Whether a declaration starts on the line, looking only into nodes that span it.
    def declaration_at?(line)
      nodes = [@source.result.value]
      while (node = nodes.pop)
        return true if node.start_line == line && declaration?(node)

        nodes.concat(node.compact_child_nodes.select { |child| line.between?(child.start_line, child.end_line) })
      end
      false
    end

    def declaration?(node)
      case node
      when Prism::ClassNode, Prism::ModuleNode, Prism::DefNode, Prism::AliasMethodNode
        true
      when Prism::CallNode
        return false if node.receiver && !node.receiver.is_a?(Prism::SelfNode)
        return true if %i[attr attr_reader attr_writer attr_accessor alias_method define_method].include?(node.name)
        return true if node.name == :private_constant && node.arguments
        return true if @source.packs.macro(node.name)&.defines

        %i[public private protected private_class_method public_class_method module_function].include?(node.name) &&
          node.arguments&.arguments&.any? { |arg| declaration?(arg) }
      else
        /\A(?:class_variable|instance_variable|constant(?:_path)?)_(?:\w+_)?(?:write|target)_node\z/.match?(node.type)
      end
    end

    def validate(directive, line)
      name, argument = directive.name, directive.argument
      word, inner = name.match(/\A([a-z]+)(?:\((.*)\))?\z/).captures
      return "malformed # declscope:#{name}: write # declscope:#{word} #{inner}" if inner && %w[ignore namespace].include?(word)

      case word
      when "ignore"
        validate_ignore(directive.rules)
      when "namespace", "core"
        return "declscope:#{name} must appear before the first statement" unless line < @first
        return validate_namespace(argument) if name == "namespace"

        "# declscope:core takes no argument" if inner || !argument.empty?
      when "private", "shared"
        validate_scope(name, argument)
      else
        "unknown directive declscope:#{word}#{Declscope.suggest(word, %w[private shared ignore namespace core])}"
      end
    end

    def validate_ignore(rules)
      return "empty rule name in declscope:ignore" if rules.include?("")

      bad = (rules - Rule::NAMES).first
      "unknown rule #{bad.inspect} in declscope:ignore (want one of #{Rule::NAMES.join(', ')})#{Declscope.suggest(bad, Rule::NAMES)}" if bad
    end

    def validate_scope(name, argument)
      return "malformed # declscope:#{name} #{argument}: write # declscope:shared#{argument}" if argument.start_with?("(")
      unless Directive.scope?(name)
        return "malformed # declscope:#{name}: write # declscope:#{name == "private()" ? "private" : name.sub("private", "shared")}"
      end

      scope = begin
        Scope.parse(name)
      rescue ArgumentError => e
        return e.message
      end
      return "malformed # declscope:shared #{argument}: write # declscope:shared(#{argument})" if name == "shared" && argument.match?(/\A[^\s,()]+(?:\s*,\s*[^\s,()]+)*\z/)
      return "# declscope:#{name} takes no argument" unless argument.empty?
      if !scope.classic? && @source.config["compat"] == "declscope"
        return "# declscope:#{name} is not available with compat: declscope (use private, shared(test) or shared)"
      end
      return unless scope.principals.include?(:test) && @source.test?
      return "malformed # declscope:shared(test) in a test file: write # declscope:shared" if name == "shared(test)"

      "malformed # declscope:#{name} in a test file: a test file cannot name the test principal"
    end

    def validate_namespace(argument)
      return "declscope:namespace requires a name" if argument.empty?
      unless argument.match?(%r{\A(?:[[:alnum:]_.-]+/)*[a-z][a-z0-9]*(?:_[a-z0-9]+)*\z})
        return "namespace #{argument.inspect} is not a valid snake_case identifier"
      end
      return if @source.directory?(File.dirname(argument))

      "namespace #{argument.inspect} names a directory that does not exist"
    end

    def namespace_identity(directive)
      dir = File.dirname(@source.path)
      return [dir, ""] if directive.name == "core"

      path = Pathname.new(dir).join(directive.argument).cleanpath
      [path.dirname.to_s, path.basename.to_s]
    end

    def conflict(directive, group)
      name = directive.name
      if group.any? { |other| other.name == name && other.rules.uniq.sort == directive.rules.uniq.sort }
        return "duplicate declscope:#{name} directive"
      end
      if Directive.scope?(name) && (other = group.find { |d| Directive.scope?(d.name) })
        return "conflicting scope directives: # declscope:#{other.name} and # declscope:#{name}"
      end
      if %w[namespace core].include?(name) && identity
        return "conflicting namespace directives: a core file's namespace is the core"
      end
      nil
    end
  end
end
