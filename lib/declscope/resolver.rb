# frozen_string_literal: true

module Declscope
  class Resolver
    # Direct relations of each [module, level], from the syntax.
    Links = Struct.new(:parents, :includes, :prepends) do
      def of(key) = [parents[key], includes.fetch(key, nil), prepends.fetch(key, nil)]
      def keys = parents.keys | includes.keys | prepends.keys
    end

    # definitions: declarations by [owner, level] and name.
    # runtime: ancestor chains from a fresh snapshot, by [module, level]. They replace the syntax's.
    def initialize(modules, edges, definitions, runtime: {})
      @runtime = runtime
      @definitions = definitions
      read_edges(modules, edges)
      place_all
    end

    # Move to other modules and edges, computing again only the chains the difference reaches.
    # Returns [key, chain before, chain after] for each chain that changed.
    def restructure(modules, edges)
      old_modules, old = @modules, @links
      read_edges(modules, edges)
      forget
      @lineage = @hosts_lineage = @related = nil
      changed = (old.keys | @links.keys).reject { |key| old.of(key) == @links.of(key) }
      owners = (modules.keys - old_modules.keys) + (old_modules.keys - modules.keys)
      changed.concat(owners.product(LEVELS))
      # Nothing lists a key without a module, such as Object, below the modules on its chain.
      changed.concat(@chains.keys.reject { |owner, _| modules.key?(owner) })
      reached = changed.flat_map { |key| [key, *children(key)] }.uniq
      before = reached.to_h { |key| [key, take(key)] }
      reached.each { |key| place(key) if modules.key?(key.first) }
      if @cyclic
        # A cycle's chains depend on where the walk entered it, so walk everything in order.
        before = @chains.merge(before)
        place_all
      end
      before.filter_map { |key, chain| [key, chain, chain(key)] if chain && chain != chain(key) }
    end

    # Drop resolutions after a name gained or lost a declaration. Chains stay.
    def forget = @resolved = @tables = nil

    def chain(key)
      if @chains.key?(key)
        @cyclic = true if @walking&.include?(key)
        return @chains[key]
      end
      return @chains[key] = @runtime[key] if @runtime.key?(key)

      # Stop cycles when a guessed constant path points back to a descendant.
      @chains[key] = []
      (@walking ||= Set.new) << key
      parent, includes, prepends = @links.of(key)
      result = parent ? chain(parent).dup : []
      includes&.each { |mod| insert_chain(result, chain(mod)) }
      result.unshift(key)
      prepends&.each { |mod| insert_chain(result, chain(mod)) }
      @walking.delete(key)
      @chains[key] = result.uniq
    end

    def children(key) = @children.fetch(key, [])

    # Every module on either side of owner's ancestor chains.
    def lineage(owner)
      @lineage ||= {}
      @lineage[owner] ||= (chain([owner, :instance]) + chain([owner, :singleton])).to_set(&:first)
    end

    # How a module relates to a declaration's module: :descendant, :ancestor or nil. Mixins that
    # neither chain relates follow the classes that include them: self in such a mixin is always
    # an instance of what all those classes descend from.
    def relation(owner, holder)
      return if owner == holder
      return :descendant if lineage(owner).include?(holder)
      return :ancestor if lineage(holder).include?(owner)
      return :descendant if hosts_lineage(owner).include?(holder)

      :ancestor if hosts_lineage(holder).include?(owner)
    end

    # Modules that owner's included hook mixes into its includers.
    def handed_over(owner) = @deferred.fetch([owner, :instance], []).map { |_, (target, _)| target }

    def related(decl)
      key = [decl.owner, decl.level]
      @related ||= {}
      @related[key] ||= (chain(key) + children(key).flat_map { |child| chain(child) }).uniq
    end

    def unknown?(decl)
      related(decl).any? { |owner, _| @unknown.include?(owner) }
    end

    # Declarations a reference may reach.
    def resolve(site)
      return find_constant(site) if site.kind == :constant

      @resolved ||= {}
      @resolved[[site.owner, site.level, site.name, site.kind, site.via]] ||= resolve_member(site)
    end

    private

    LEVELS = %i[instance singleton].freeze
    private_constant :LEVELS

    def read_edges(modules, edges)
      @modules = modules
      @unknown = Set.new
      @links = Links.new({}, {}, {})
      @deferred = Hash.new { |h, k| h[k] = [] }
      edges.each { |edge| add_edge(*edge) }
      apply_deferred unless @deferred.empty?
    end

    def place_all
      @chains, @children, @cyclic = {}, {}, false
      @modules.each_key { |owner| LEVELS.each { |level| place([owner, level]) } }
    end

    # What the lineages of all classes that include owner share.
    def hosts_lineage(owner)
      @hosts_lineage ||= {}
      @hosts_lineage[owner] ||= if @modules[owner] == :module
                                  hosts = LEVELS.flat_map { |level| children([owner, level]).map(&:first) }.uniq
                                  hosts.select { |host| @modules[host] == :class }.map { |host| lineage(host) }.reduce(:&)
                                end || Set.new
    end

    # Compute a chain and enter it below every module on it.
    def place(key) = chain(key).each { |ancestor| (@children[ancestor] ||= Set.new) << key }

    # Forget a chain and return it.
    def take(key)
      chain = @chains.delete(key)
      chain&.each { |ancestor| @children[ancestor]&.delete(key) }
      chain
    end

    def resolve_member(site)
      key = [site.owner, site.level]
      if site.via == :included
        dependents = children([site.owner, :instance]).map { |child, _| [child, :singleton] }
      else
        found = lookup(key, site)
        return [found] if found

        dependents = children(key)
      end
      results = dependents.filter_map { |child| lookup(child, site) }.uniq(&:object_id)
      if results.empty? && site.kind == :method && site.via != :super
        fallback = @definitions.dig(["Object", :instance], site.name)
        results << fallback if fallback
      end
      results
    end

    # owner: a module name, or the constant path of a module in an array. Without parents the edge
    # is known from a pack and matters only if the project reopens its target.
    def add_edge(owner, kind, raw, parents)
      owner = resolve_module(owner.first, parents) or return if owner.is_a?(Array)
      target = resolve_module(raw, parents || [])
      unless target
        return unless parents
        @unknown << owner unless %w[Object BasicObject Kernel].include?(raw) || @runtime.key?([owner, :instance])
        return
      end
      case kind
      when :includer_include, :includer_extend, :includer_prepend
        @deferred[[owner, :instance]] << [kind.to_s.delete_prefix("includer_").to_sym, [target, :instance]]
      when :superclass
        %i[instance singleton].each { |side| @links.parents[[owner, side]] = [target, side] }
      when :extend
        link(@links.includes, [owner, :singleton], [target, :instance])
      when :include, :prepend
        link(kind == :include ? @links.includes : @links.prepends, [owner, :instance], [target, :instance])
        class_methods = "#{target}::ClassMethods"
        link(@links.includes, [owner, :singleton], [class_methods, :instance]) if @modules.key?(class_methods)
      end
    end

    def link(table, key, target) = (table[key] ||= []) << target

    # A mixin inside a concern's included block goes to each includer, right after the concern.
    def apply_deferred
      includes = @links.includes
      includes.keys.select { |_, level| level == :instance }.each do |key|
        includes[key] = includes[key].flat_map { |mod| expand_deferred(key, mod, Set[mod]) }
      end
    end

    def expand_deferred(key, mod, seen)
      @deferred.fetch(mod, []).each_with_object([mod]) do |(kind, target), result|
        case kind
        when :include
          result.concat(expand_deferred(key, target, seen << target)) unless seen.include?(target)
        when :extend then link(@links.includes, [key.first, :singleton], target)
        when :prepend then link(@links.prepends, key, target)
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
        parents.each do |owner|
          candidate = "#{owner}::#{raw}"
          return candidate if @modules.key?(candidate)
        end
      end
      name = raw.delete_prefix("::")
      name if @modules.key?(name)
    end

    def find_constant(site)
      prefix, separator, name = site.name.rpartition("::")
      if separator.empty?
        site.parents.each do |owner|
          found = constant(owner, name)
          return [found] if found
        end
        start = site.owner
      elsif prefix.empty?
        return [constant("", name)].compact
      else
        start = resolve_module(prefix, site.parents)
        return [] unless start
      end
      chain([start, :instance]).each do |owner, _|
        found = constant(owner, name)
        return [found] if found
      end
      separator.empty? ? [constant("", name)].compact : []
    end

    def constant(owner, name) = @definitions.dig([owner, :constant], name)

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
