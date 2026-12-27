# frozen_string_literal: true

require "set"

module Declscope
  # The relation between one use and the declaration it reaches.
  # namespace is nil when the use's namespace has no name (a core namespace).
  Access = Data.define(:namespace, :same_namespace, :from_test, :descendant, :ancestor) do
    def self.local = new(nil, true, false, false, false)
  end

  # A scope is the set of principals that may use a declaration from another
  # namespace. The declaration's own namespace may always use it.
  # private = {}, shared(test) = {test}, shared = everyone.
  class Scope
    RELATIONS = %i[test descendants ancestors].freeze
    EVERYONE = :everyone
    # Names drop at 1: relations describe intent and survive new subclasses.
    DROP_ORDER = { test: 0, ancestors: 2, descendants: 3 }.freeze
    NAME = %r{\A(?:[[:alnum:]_.-]+/)*[a-z0-9]+(?:_[a-z0-9]+)*\z}

    attr_reader :principals

    def initialize(principals)
      set = Set.new(principals)
      @principals = (set.include?(EVERYONE) ? Set[EVERYONE] : set).freeze
      freeze
    end

    PRIVATE = new([])
    SHARED_TEST = new([:test])
    SHARED = new([EVERYONE])
    CLASSIC = [PRIVATE, SHARED_TEST, SHARED].freeze

    # Returns the scope a directive spells, or nil when it is not a scope directive.
    # Raises ArgumentError for a malformed or unknown principal.
    def self.parse(spelling)
      @parsed ||= {}
      @parsed.fetch(spelling) { @parsed[spelling] = parse!(spelling) }
    end

    def self.parse!(spelling)
      case spelling
      when "private" then PRIVATE
      when "shared" then SHARED
      when /\Ashared\((.*)\)\z/
        parts = Regexp.last_match(1).split(",", -1).map(&:strip)
        raise ArgumentError, "empty principal in # declscope:#{spelling}" if parts.empty? || parts.include?("")

        new(parts.map do |part|
          next part.to_sym if RELATIONS.include?(part.to_sym)
          raise ArgumentError, "unknown principal #{part.inspect} in # declscope:#{spelling}" unless part.match?(NAME)

          part
        end)
      end
    end

    def everyone? = principals.include?(EVERYONE)
    def names = principals.grep(String)
    def classic? = CLASSIC.include?(self)

    # Is self at most as wide as other?
    def <=(other) = other.everyone? || (!everyone? && principals <= other.principals)

    def ==(other) = other.is_a?(Scope) && principals == other.principals
    alias eql? ==
    def hash = principals.hash

    def admits?(use)
      return true if use.same_namespace || everyone?

      (use.from_test && principals.include?(:test)) ||
        (use.descendant && principals.include?(:descendants)) ||
        (use.ancestor && principals.include?(:ancestors)) ||
        (!use.namespace.nil? && principals.include?(use.namespace))
    end

    # The principal that explains one use, in order of preference.
    def self.explain(use)
      return [] if use.same_namespace
      return [:test] if use.from_test
      return [:descendants] if use.descendant
      return [:ancestors] if use.ancestor

      [use.namespace || EVERYONE]
    end

    # The narrowest scope that admits every use. Past max_names names, it is shared.
    # Classic scopes are the three spellings that the Go version understands.
    def self.narrowest(uses, max_names: 3, classic: false)
      return PRIVATE if uses.empty?

      uses = uses.uniq
      return CLASSIC.find { |scope| uses.all? { |use| scope.admits?(use) } } if classic

      principals = uses.flat_map { |use| explain(use) }.uniq
      return SHARED if principals.include?(EVERYONE)

      new(principals).trim(uses, max_names:)
    end

    # Drop every principal that no use needs, in drop order.
    def trim(uses, max_names: 3)
      return PRIVATE if uses.empty?

      uses = uses.uniq
      return Scope.narrowest(uses, max_names:) if everyone?

      kept = principals.to_a
      kept.sort_by { |p| [DROP_ORDER.fetch(p, 1), p.to_s] }.each do |p|
        rest = Scope.new(kept - [p])
        kept -= [p] if uses.all? { |use| rest.admits?(use) }
      end
      kept.grep(String).size > max_names ? SHARED : Scope.new(kept)
    end

    def to_s
      return "shared" if everyone?
      return "private" if principals.empty?

      relations = RELATIONS.select { |r| principals.include?(r) }
      "shared(#{(relations + names.sort).join(', ')})"
    end
    alias inspect to_s
  end
end
