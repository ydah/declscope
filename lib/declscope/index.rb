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

  # evidence lists "static" for a use read from syntax and "observed" for one recorded by a trace.
  UseSite = Data.define(:kind, :owner, :name, :level, :file, :location, :parents, :via, :evidence) do
    include Site
    def initialize(kind:, owner:, name:, level:, file:, location:, parents:, via:, evidence: STATIC) = super
    def static? = evidence.include?("static")
    def certain = true
    def from_test = file.test?
  end

  STATIC = ["static"].freeze

  class Index
    # The index events one file produces. Recording them lets later indexes replay them.
    class Facts
      EVENTS = %i[define_module inherit declare visibility use reserve possible dynamic block_rename generated].freeze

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

    def initialize(sources, possible_names: [], evidence: nil)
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
      @module_files = Hash.new { |h, k| h[k] = [] }
      @evidence = evidence
      sources.each do |file|
        @replaying = file
        file.facts.each do |event, args, options|
          # Declarations are mutable, so each index replays its own copy.
          args = [args.first.dup] if event == :declare
          public_send(event, *args, **options)
        end
      end
      @replaying = nil
      @pending_visibility.each { |key, value| visibility(*key, value) }
      @runtime = evidence ? evidence.fresh_modules(@module_files) : {}
      @by_path = sources.to_h { |file| [file.path, file] }
      apply_runtime
      @resolver = Resolver.new(@modules, @edges, @definitions, @constants, runtime: runtime_chains)
      @declarations = (@definitions.values.flat_map(&:values) + @constants.values)
                      .sort_by { |d| [d.file.path, d.location.start_offset] }
      @uses = {}.compare_by_identity
      @sites.each { |site| connect(site) }
      @sites.clear
      observe if evidence
    end

    # Modules whose structure came from a fresh snapshot.
    def runtime?(owner) = @runtime.key?(owner)
    def module_files = @module_files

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
      return false if @evidence&.defined_names(decl.owner)&.include?(new_name)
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
      @module_files[name] << @replaying.path if @replaying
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

    # A pack macro claims to generate a method with this visibility.
    def generated(owner, level, name, visibility, macro)
      (@generated ||= []) << [owner, level, name, visibility, macro]
    end

    def claims = @generated || []
    def possible(name) = @possible << name
    def dynamic(owner, kind) = @dynamic[owner] << kind
    def block_rename(name) = @blocked << name

    private

    LEVELS = { "instance" => :instance, "singleton" => :singleton }.freeze

    # T1 wins for visibility, and adds methods only the runtime shows, such as define_method in a loop.
    def apply_runtime
      @runtime.each do |owner, data|
        @modules[owner] ||= :module
        data.fetch("methods").each do |key, (visibility, path, line)|
          level, name = key.split(" ", 2)
          level = LEVELS.fetch(level)
          decl = @definitions[[owner, level]][name]
          if decl
            decl.visibility = visibility.to_sym
          elsif (file = @by_path[path]) && line && !Packs.for(file.config, file.root).hook?(name.to_sym)
            location = line_location(file, line)
            declare(Declaration.new(:method, owner, name, level, visibility.to_sym, file, location, location, []))
          end
        end
      end
    end

    def runtime_chains
      @runtime.each_with_object({}) do |(owner, data), chains|
        chains[[owner, :instance]] = data.fetch("ancestors").map { |name| [name, :instance] }
        chains[[owner, :singleton]] = data.fetch("singleton").map { |name, level| [name, LEVELS.fetch(level)] }
      end
    end

    # Add calls observed in tests. A call at the same line as a static use adds to that use's evidence.
    def observe
      @evidence.calls.each do |path, line, owner, name, level|
        file = @by_path[path]
        decl = @definitions.fetch([owner, LEVELS.fetch(level)], {})[name]
        next unless file && decl && !file.equal?(decl.file)

        uses = (@uses[decl] ||= [])
        if (i = uses.index { |u| u.file.equal?(file) && u.line == line })
          uses[i] = uses[i].with(evidence: (uses[i].evidence + ["observed"]).uniq)
        else
          uses << UseSite.new(kind: :method, owner: enclosing_owner(file, line), name:, level: decl.level, file:,
                              location: line_location(file, line), parents: [], via: :observed,
                              evidence: ["observed"])
        end
      end
    end

    def enclosing_owner(file, line)
      @methods_by_file ||= @declarations.select { |d| d.kind == :method }.group_by(&:file)
      enclosing = @methods_by_file.fetch(file, []).select do |d|
        d.start.start_line <= line && d.start.end_line >= line
      end
      enclosing.max_by { |d| d.start.start_line }&.owner || "Object"
    end

    def line_location(file, line)
      @prism_sources ||= {}
      source = @prism_sources[file.path] ||= Prism.parse(file.content).source
      start = source.offsets.fetch(line - 1)
      text = file.content.byteslice(start..).to_s[/\A[^\n]*/]
      indent = text[/\A\s*/].bytesize
      Prism::Location.new(source, start + indent, [text.bytesize - indent, 0].max)
    end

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
