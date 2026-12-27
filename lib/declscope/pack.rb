# frozen_string_literal: true

require "digest"
require "json"

module Declscope
  # A knowledge pack tells the index what a framework does that syntax alone cannot show.
  # Packs hold declarations only, so their content can key a cache.
  class Pack
    Macro = Data.define(:pattern, :positional, :keywords, :defines, :private_if)
    Block = Data.define(:name, :receivers, :self_is)
    SELVES = %i[same unknown instance includer_body includer_singleton].freeze
    KINDS = %i[method ivar].freeze

    attr_reader :name, :version, :gem, :requirement, :rebinds, :macros, :blocks, :reflections,
                :evaluators, :ancestry, :derivations

    def self.define(name, version:, &)
      pack = new(name, version)
      pack.instance_eval(&)
      pack.freeze
      registry[name] = pack
    end

    # Packs defined so far, by name. Loading a pack file adds to it.
    def self.registry = @registry ||= {}

    def initialize(name, version)
      raise ArgumentError, "pack name #{name.inspect} must be lowercase" unless name.to_s.match?(/\A[a-z][a-z0-9_-]*\z/)

      @name, @version = name.to_s, version
      @hooks, @rebinds, @evaluators = [], [], []
      @macros, @blocks, @reflections, @ancestry, @derivations = [], [], {}, {}, []
    end

    def applies_to(gem:, versions: ">= 0")
      @gem = gem
      @requirement = Gem::Requirement.new(versions)
    end

    # Methods the framework calls by name. They are neither reported nor checked for naming.
    def hooks(*names) = @hooks.concat(names)

    # Calls whose block runs with an unknown self, and whose string argument is evaluated.
    def rebind(*names) = @rebinds.concat(names)

    # Calls that evaluate a string argument as code.
    def evaluate(*names) = @evaluators.concat(names)

    # Calls whose first symbol argument names a method or variable to read.
    def reflect(*names, kind:)
      raise ArgumentError, "unknown reflection kind #{kind.inspect}" unless KINDS.include?(kind)

      names.each { |name| @reflections[name] = kind }
    end

    # What a class or module defined outside the project inherits, for projects that reopen it.
    def inherits(name, superclass: nil, include: [])
      edges = Array(include).map { |mod| [:include, mod] }
      @ancestry[name] = superclass ? [[:superclass, superclass], *edges] : edges
    end

    # Calls that reach a method of another name, as be_empty reaches empty?. to: templates for sub.
    def derive(pattern, to:)
      @derivations << [pattern, Array(to)]
    end

    def block(name, self_is:, receivers: nil)
      raise ArgumentError, "unknown self_is #{self_is.inspect}" unless SELVES.include?(self_is)

      @blocks << Block.new(name, receivers&.map(&:to_s), self_is)
    end

    # A macro whose symbol arguments name methods or variables. positional: :first takes only the first
    # one. defines: names: :positional declares the named methods, private when the keyword in private_if is true.
    def macro(pattern, uses: {}, defines: nil)
      unknown = uses.keys - %i[positional keywords]
      raise ArgumentError, "unknown macro uses key #{unknown.first.inspect}" unless unknown.empty?

      @macros << Macro.new(pattern, uses.fetch(:positional, false), uses.fetch(:keywords, []).map(&:to_s),
                           defines && defines[:names] == :positional, defines&.dig(:private_if)&.to_s)
    end

    def to_h
      { name:, version:, gem:, requirement: requirement&.to_s, hooks: hooks.map(&:to_s).sort,
        rebinds: rebinds.map(&:to_s).sort, evaluators: evaluators.map(&:to_s).sort,
        reflections: reflections.to_a.map { |n, k| [n.to_s, k.to_s] }.sort,
        ancestry: ancestry.sort.map { |name, edges| [name, edges.map { |edge| edge.map(&:to_s) }] },
        derivations: derivations.map { |pattern, to| [pattern.source, to] },
        blocks: blocks.map { |b| [b.name.to_s, b.receivers, b.self_is.to_s] },
        macros: macros.map { |m| [m.pattern.is_a?(Regexp) ? m.pattern.source : m.pattern.to_s, m.positional, m.keywords, m.defines, m.private_if] } }
    end

    def digest = @digest ||= Digest::SHA256.hexdigest(JSON.generate(to_h))

    def freeze
      digest
      super
    end
  end
end
