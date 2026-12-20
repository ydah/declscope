# frozen_string_literal: true

module Declscope
  class Resolver
    # runtime: ancestor chains from a fresh snapshot, by [module, level]. They replace the syntax's.
    def initialize(modules, edges, definitions, constants, runtime: {})
      @runtime = runtime
      @modules = modules
      @definitions = definitions
      @constants = constants
      @chains = {}
      @children = Hash.new { |h, k| h[k] = [] }
      @unknown = Set.new
      @parents = {}
      @includes = Hash.new { |h, k| h[k] = [] }
      @prepends = Hash.new { |h, k| h[k] = [] }
      @deferred = Hash.new { |h, k| h[k] = [] }
      edges.each { |edge| add_edge(*edge) }
      apply_deferred unless @deferred.empty?
      modules.each_key do |owner|
        %i[instance singleton].each do |level|
          key = [owner, level]
          chain(key).each { |ancestor| @children[ancestor] << key }
        end
      end
    end

    def chain(key)
      return @chains[key] if @chains.key?(key)
      return @chains[key] = @runtime[key] if @runtime.key?(key)

      # Stop cycles when a guessed constant path points back to a descendant.
      @chains[key] = []
      result = @parents[key] ? chain(@parents[key]).dup : []
      @includes[key].each { |mod| insert_chain(result, chain(mod)) }
      result.unshift(key)
      @prepends[key].each { |mod| insert_chain(result, chain(mod)) }
      @chains[key] = result.uniq
    end

    def children(key) = @children.fetch(key, [])

    # Every module on either side of owner's ancestor chains.
    def lineage(owner)
      @lineage ||= {}
      @lineage[owner] ||= (chain([owner, :instance]) + chain([owner, :singleton])).to_set(&:first)
    end

    def related(decl)
      key = [decl.owner, decl.level]
      @related ||= {}
      @related[key] ||= (chain(key) + @children[key].flat_map { |child| chain(child) }).uniq
    end

    def unknown?(decl)
      related(decl).any? { |owner, _| @unknown.include?(owner) }
    end

    def resolve(site)
      return resolve_constant(site) if site.kind == :constant

      @resolved ||= {}
      @resolved[[site.owner, site.level, site.name, site.kind, site.via]] ||= resolve_member(site)
    end

    private

    def resolve_member(site)
      key = [site.owner, site.level]
      if site.via == :included
        dependents = @children[[site.owner, :instance]].map { |child, _| [child, :singleton] }
      else
        found = lookup(key, site)
        return [found] if found

        dependents = @children[key]
      end
      results = dependents.filter_map { |child| lookup(child, site) }.uniq(&:object_id)
      if results.empty? && site.kind == :method && site.via != :super
        fallback = @definitions[["Object", :instance]][site.name]
        results << fallback if fallback
      end
      results
    end

    def add_edge(owner, kind, raw, parents)
      target = resolve_module(raw, parents)
      unless target
        @unknown << owner unless %w[Object BasicObject Kernel].include?(raw) || @runtime.key?([owner, :instance])
        return
      end
      case kind
      when :includer_include, :includer_extend, :includer_prepend
        @deferred[[owner, :instance]] << [kind.to_s.delete_prefix("includer_").to_sym, [target, :instance]]
      when :superclass
        %i[instance singleton].each { |side| @parents[[owner, side]] = [target, side] }
      when :extend
        @includes[[owner, :singleton]] << [target, :instance]
      when :include, :prepend
        collection = kind == :include ? @includes : @prepends
        collection[[owner, :instance]] << [target, :instance]
        class_methods = "#{target}::ClassMethods"
        @includes[[owner, :singleton]] << [class_methods, :instance] if @modules.key?(class_methods)
      end
    end

    # A mixin inside a concern's included block goes to each includer, right after the concern.
    def apply_deferred
      @includes.keys.select { |_, level| level == :instance }.each do |key|
        @includes[key] = @includes[key].flat_map { |mod| expand_deferred(key, mod, Set[mod]) }
      end
    end

    def expand_deferred(key, mod, seen)
      @deferred.fetch(mod, []).each_with_object([mod]) do |(kind, target), result|
        case kind
        when :include
          result.concat(expand_deferred(key, target, seen << target)) unless seen.include?(target)
        when :extend then @includes[[key.first, :singleton]] << target
        when :prepend then @prepends[key] << target
        end
      end
    end

    def insert_chain(chain, modules)
      position = 0
      modules.each do |key|
        existing = chain.index(key)
        if existing
          position = [position, existing + 1].max
        else
          chain.insert(position, key)
          position += 1
        end
      end
    end

    def resolve_module(raw, parents)
      return unless raw

      unless raw.start_with?("::")
        parents.each do |owner, _|
          candidate = "#{owner}::#{raw}"
          return candidate if @modules.key?(candidate)
        end
      end
      name = raw.delete_prefix("::")
      name if @modules.key?(name)
    end

    def resolve_constant(site)
      @constant_uses ||= {}.compare_by_identity
      memo = @constant_uses[site.parents] ||= {}
      memo[[site.owner, site.name]] ||= find_constant(site)
    end

    def find_constant(site)
      prefix, separator, name = site.name.rpartition("::")
      if separator.empty?
        site.parents.each do |owner, _|
          found = @constants[[owner, name]]
          return [found] if found
        end
        start = site.owner
      elsif prefix.empty?
        return [@constants[["", name]]].compact
      else
        start = resolve_module(prefix, site.parents)
        return [] unless start
      end
      chain([start, :instance]).each do |owner, _|
        found = @constants[[owner, name]]
        return [found] if found
      end
      separator.empty? ? [@constants[["", name]]].compact : []
    end

    def lookup(key, site)
      return search(key, site) if site.via == :super

      table(key, site.kind == :method)[site.name]
    end

    # Every name visible from key: methods from the nearest ancestor, variables from the farthest.
    def table(key, nearest)
      @tables ||= {}
      @tables[[key, nearest]] ||= begin
        merged = {}
        ancestors = nearest ? chain(key).reverse_each : chain(key)
        ancestors.each { |ancestor| (defs = @definitions.fetch(ancestor, nil)) && merged.update(defs) }
        merged
      end
    end

    def search(key, site)
      search = chain(key)
      position = search.index([site.owner, site.level])
      return unless position

      search.drop(position + 1).each do |ancestor|
        found = @definitions.fetch(ancestor, nil)&.[](site.name)
        return found if found
      end
      nil
    end
  end
end
