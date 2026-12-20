# frozen_string_literal: true

require "prism"
require "set"
require_relative "packs"
require_relative "index/collector"
require_relative "resolver"

module Declscope
  module Site
    def line = location.start_line
    def column = location.start_column
  end

  Declaration = Struct.new(:kind, :owner, :name, :level, :visibility, :file, :location, :start, :parents) do
    include Site
  end

  # evidence is "static" for a use read from syntax and "observed" for one recorded by a trace.
  UseSite = Data.define(:kind, :owner, :name, :level, :file, :location, :parents, :via, :evidence) do
    include Site
    def initialize(kind:, owner:, name:, level:, file:, location:, parents:, via:, evidence: "static") = super
    def certain = true
    def from_test = file.test?
  end

  class Index
    # The index events one file produces. Recording them lets later indexes replay them.
    class Facts
      EVENTS = %i[define_module inherit declare visibility use reserve possible dynamic block_rename].freeze

      attr_reader :events

      def initialize = @events = []

      EVENTS.each do |event|
        define_method(event) { |*args, **options| @events << [event, args, options] }
      end

      def self.collect(file)
        facts = new
        Collector.new(facts, file).visit(file.result.value)
        facts.events.freeze
      end
    end

    attr_reader :declarations

    def initialize(sources, possible_names: [])
      @definitions = Hash.new { |h, key| h[key] = {} }
      @constants = {}
      @modules = {}
      @edges = []
      @sites = []
      @possible = Set.new(possible_names)
      @dynamic = Hash.new { |h, key| h[key] = Set.new }
      @blocked = Set.new
      @reserved = Set.new
      @pending_visibility = {}
      @visibility_sites = Hash.new { |h, k| h[k] = [] }
      @seen_initializers = Set.new
      sources.each do |file|
        file.facts.each do |event, args, options|
          # Declarations are mutable, so each index replays its own copy.
          args = [args.first.dup] if event == :declare
          public_send(event, *args, **options)
        end
      end
      @pending_visibility.each { |key, value| visibility(*key, value) }
      @resolver = Resolver.new(@modules, @edges, @definitions, @constants)
      @declarations = (@definitions.values.flat_map(&:values) + @constants.values)
                      .sort_by { |d| [d.file.path, d.location.start_offset] }
      @uses = {}.compare_by_identity
      @sites.each { |site| connect(site) }
      @sites.clear
    end

    def uses(declaration) = @uses.fetch(declaration, [])
    def ancestors(owner) = @resolver.chain([owner, :instance]).map(&:first)
    def mixin?(decl) = @modules[decl.owner] == :module
    def module?(name) = @modules.key?(name)
    def modules = @modules.keys
    def chain(owner, level) = @resolver.chain([owner, level])
    def children(owner, level) = @resolver.children([owner, level])
    def descends?(owner, ancestor) = owner != ancestor && @resolver.lineage(owner).include?(ancestor)

    def uncertain?(decl)
      @possible.include?(decl.name) || @resolver.related(decl).any? do |owner, _|
        risks = @dynamic.fetch(owner, [])
        risks.include?(:all) || risks.include?(decl.kind)
      end
    end

    def renamable?(decl, new_name)
      return false if uncertain?(decl) || @possible.include?(new_name) || @blocked.include?(decl.name)
      return false if @reserved.include?(new_name) || @resolver.unknown?(decl)
      return false if decl.kind == :constant && @modules.key?([decl.owner, decl.name].reject(&:empty?).join("::"))

      if decl.kind == :constant
        return false if @constants.any? { |(_, name), other| !other.equal?(decl) && [decl.name, new_name].include?(name) }
      end

      @resolver.related(decl).none? do |key|
        prior = @definitions[key][decl.name]
        (prior && !prior.equal?(decl)) || @definitions[key].key?(new_name) || @constants.key?([key.first, new_name])
      end
    end

    def define_module(name, kind)
      @modules[name] = kind
    end

    def inherit(owner, kind, raw, parents)
      @edges << [owner, kind, raw, parents]
    end

    def declare(decl, initializer: false)
      key = [decl.owner, decl.level]
      case decl.kind
      when :constant
        @blocked << decl.name if @constants.key?([decl.owner, decl.name])
        @constants[[decl.owner, decl.name]] ||= decl
      when :method
        @blocked << decl.name if @definitions[key].key?(decl.name)
        @definitions[key][decl.name] = decl
      else
        replace = initializer && @seen_initializers.add?([key, decl.name])
        @definitions[key][decl.name] = decl if replace || !@definitions[key].key?(decl.name)
      end
    end

    def visibility_sites(decl)
      level = decl.kind == :constant ? :constant : decl.level
      @visibility_sites.fetch([decl.owner, level, decl.name], [])
    end

    def visibility(owner, level, name, visibility, site = nil)
      @visibility_sites[[owner, level, name]] << site if site
      decl = level == :constant ? @constants[[owner, name]] : @definitions[[owner, level]][name]
      if decl
        decl.visibility = visibility
      else
        @pending_visibility[[owner, level, name]] = visibility
      end
    end

    def use(site)
      @sites << site
      reserve(site.name)
    end

    def reserve(name) = @reserved << name.to_s
    def possible(name) = @possible << name
    def dynamic(owner, kind) = @dynamic[owner] << kind
    def block_rename(name) = @blocked << name

    private

    def connect(site)
      targets = @resolver.resolve(site)
      @blocked << site.name if targets.length > 1 || site.via == :super
      targets.each do |decl|
        next if site.file.equal?(decl.file) && site.location.start_offset == decl.location.start_offset

        (@uses[decl] ||= []) << site
      end
    end
  end
end
