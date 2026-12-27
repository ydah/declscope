# frozen_string_literal: true

require "set"

module Declscope
  # A range in a source file, free of the syntax tree it came from.
  Location = Struct.new(:start_offset, :length, :start_line, :start_column, :end_line) do
    def self.from(location)
      new(location.start_offset, location.length, location.start_line, location.start_column, location.end_line)
    end

    def end_offset = start_offset + length
    def cover?(offset) = offset.between?(start_offset, end_offset)
    def slice(content) = content.byteslice(start_offset, length)
  end

  class Index
    # Every use in one file that resolves the same way. positions packs four integers per use:
    # start offset, length, line and column. base is the last segment of a constant path.
    Reference = Struct.new(:kind, :owner, :name, :level, :via, :parents, :base, :positions)

    # What one file says about the project. Facts hold no tree and no reference to their file, so
    # they can be cached and passed between processes.
    class Facts
      # members: events by [owner, level, name], where constants have the level :constant. An event is
      # [:declare, declaration, initializer] or [:visibility, value, location, call]. call is the
      # location of a private_constant and its like.
      # called: how often each name is called on some object.
      attr_reader :modules, :edges, :members, :references, :possible, :called, :reserved, :dynamic, :blocked, :claims,
                  :names, :owners, :prefixes, :compact, :scattered

      # Most files leave some of these empty.
      NO_NAMES = Set.new.freeze
      NO_MEMBERS = {}.freeze
      NO_COMPACT = [].freeze
      private_constant :NO_NAMES, :NO_MEMBERS, :NO_COMPACT

      def self.collect(file, naming = nil)
        facts = new(naming)
        Collector.new(facts, file).visit(file.result.value)
        facts.finish
      end

      # naming: see compact_name.
      def initialize(naming = nil)
        @naming = naming
        @compact = NO_COMPACT
        @modules, @edges, @claims, @scattered = [], [], [], []
        @members = {}
        @references = {}
        @possible, @reserved, @dynamic, @blocked = Set.new, Set.new, Set.new, Set.new
        @called = Hash.new(0)
      end

      def finish
        @references = @references.values
        @names = @references.to_set(&:base)
        @owners = @references.to_set(&:owner)
        # Path segments that decide which module a constant path starts from.
        @prefixes = @references.select { |ref| ref.kind == :constant && ref.name.include?("::") }
                               .flat_map { |ref| ref.name.split("::")[..-2] }.to_set
        @possible, @reserved, @dynamic, @blocked, @prefixes =
          [@possible, @reserved, @dynamic, @blocked, @prefixes].map { |names| names.empty? ? NO_NAMES : names }
        @members = NO_MEMBERS if @members.empty?
        @scattered = NO_COMPACT if @scattered.empty?
        @naming = nil
        self
      end

      # The part that shapes ancestor chains.
      def structure = [modules, edges]

      # The name and level of the one method around every use of an instance variable, unless it calls super.
      def only_method(variable)
        offsets = references.select { |ref| ref.kind == :ivar && ref.name == variable }
                            .flat_map { |ref| ref.positions.each_slice(4).map(&:first) }
        methods = members.each_value.flat_map { |events| events.filter_map { |event, decl| decl if event == :declare && decl.kind == :method } }
                         .select { |decl| offsets.any? { |offset| decl.start.cover?(offset) } }
        return unless methods.one? && offsets.all? { |offset| methods[0].start.cover?(offset) }

        name, level = methods[0].name, methods[0].level
        [name, level] if references.none? { |ref| ref.via == :super && ref.name == name && ref.level == level }
      end

      # The full name of A::B in class A::B inside other modules. Which A it is depends on other files,
      # so naming tells. Without it the name counts from the top level.
      def compact_name(nesting, raw)
        name = -(@naming&.call(nesting, raw) || raw)
        @compact += [[nesting, raw, name]]
        name
      end

      # What gives the same names as here to another version of the file.
      def naming
        return if compact.empty?

        names = compact.to_h { |nesting, raw, name| [[nesting, raw], name] }
        ->(nesting, raw) { names[[nesting, raw]] }
      end

      def define_module(name, kind) = @modules << [name, kind]
      def inherit(owner, kind, raw, parents) = @edges << [owner, kind, raw, parents]

      def declare(decl, initializer: false)
        level = decl.kind == :constant ? :constant : decl.level
        event([decl.owner, level, decl.name], [:declare, decl, initializer])
      end

      def visibility(owner, level, name, value, location, call = nil)
        event([owner, level, name], [:visibility, value, location, call])
      end

      def use(kind, owner, name, level, via, parents, location)
        key = [kind, owner, name, level, via, parents]
        reference = @references[key] ||= Reference.new(*key, kind == :constant ? name.rpartition("::").last : name, [])
        reference.positions.push(location.start_offset, location.length, location.start_line, location.start_column)
      end

      def reserve(name) = @reserved << -name.to_s
      def possible_use(name) = @possible << -name
      # A call on some object, which reaches no private method.
      def call_on_object(name) = @called[-name] += 1
      def dynamic_use(owner, kind) = @dynamic << [owner, kind]
      def block_rename(name) = @blocked << -name

      # A pack macro claims to generate a method with this visibility.
      def generated(*claim) = @claims << claim

      private

      def event(key, event) = (@members[key] ||= []) << event
    end
  end
end
