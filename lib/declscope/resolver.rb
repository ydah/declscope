# frozen_string_literal: true

module Declscope
  class Resolver
    # Direct relations of each [module, level], from the syntax.
    Links = Struct.new(:parents, :includes, :prepends) do
      def of(key) = [parents[key], includes.fetch(key, nil), prepends.fetch(key, nil)]
      def keys = parents.keys | includes.keys | prepends.keys
    end

    # definitions: declarations by [owner, level] and name.
    # holders: the keys of definitions that have each name.
    # runtime: ancestor chains from a fresh snapshot, by [module, level]. They replace the syntax's.
    def initialize(modules, edges, definitions, holders, runtime: {})
      @runtime = runtime
      @definitions, @holders = definitions, holders
      read_edges(modules, edges)
      place_all
    end

    # A resolver for a copy of the same definitions.
    def copy(definitions, holders)
      @shared = true
      dup.tap { |copy| copy.definitions = [definitions, holders] }
    end

    # Move to other modules and edges, computing again only the chains the difference reaches.
    # Returns [key, chain before, chain after] for each chain that changed.
    def restructure(modules, edges)
      if @shared
        @chains, @children, @shared = @chains.dup, @children.transform_values(&:dup), false
      end
      old_modules, old = @modules, @links
      read_edges(modules, edges)
      forget
      @lineage = @hosts_lineage = @related = @heads = @prolonged = nil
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
    def forget = @resolved = nil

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

    # Constant paths that related modules inherit from and the project does not define. nil stands
    # for an expression, such as DelegateClass(Report).
    def unknown(decl)
      related(decl).flat_map { |owner, _| @modules[owner] == :external ? [owner] : @unknown.fetch(owner, []) }.uniq
    end

    # The module that a constant path means in the modules around it, leaving out what they inherit.
    def self.find(modules, raw, parents, except: nil)
      return unless raw

      unless raw.start_with?("::")
        parents.each do |owner|
          candidate = "#{owner}::#{raw}"
          return candidate if candidate != except && modules.key?(candidate)
        end
      end
      name = raw.delete_prefix("::")
      name if name != except && modules.key?(name)
    end

    # Declarations a reference may reach.
    def resolve(site)
      return find_constant(site) if site.kind == :constant

      @resolved ||= {}
      @resolved[[site.owner, site.level, site.name, site.kind, site.via]] ||= resolve_member(site)
    end

    protected

    def definitions=(definitions)
      @definitions, @holders = definitions
      forget
    end

    private

    LEVELS = %i[instance singleton].freeze
    private_constant :LEVELS

    def read_edges(modules, edges)
      @modules = modules
      # Edges with [owner, target] in place of constant paths.
      ends = edges.map do |owner, kind, raw, parents|
        owner = Resolver.find(modules, owner.first, parents) if owner.is_a?(Array)
        # Ruby evaluates a superclass before it defines the class, so class Dumper < Dumper names an outer one.
        [owner, Resolver.find(modules, raw, parents || [], except: (owner if kind == :superclass))]
      end
      connect(edges, ends)
      open = inheritable(edges, ends)
      until open.empty?
        found = open.select do |i|
          owner, kind, raw, parents = edges[i]
          target = inherited(raw, parents.first, except: (owner if kind == :superclass))
          ends[i][1] = target if target
        end
        break if found.empty?

        open -= found
        connect(edges, ends)
      end
      apply_deferred unless @deferred.empty?
    end

    # The indexes of edges whose constant path the modules around them do not define, although some
    # other module does. Ruby looks in the ancestors of the innermost module before the top level.
    def inheritable(edges, ends)
      nested = @modules.each_key.with_object(Set.new) { |name, all| all << name.rpartition("::").last if name.include?("::") }
      edges.each_index.select do |i|
        _, _, raw, parents = edges[i]
        next if raw.nil? || raw.start_with?("::") || parents.nil? || parents.empty?

        target = ends[i][1]
        (target.nil? || target == raw) && nested.include?(raw[/\w+\z/])
      end
    end

    # The module that a constant path means through the ancestors of owner.
    def inherited(raw, owner, except: nil)
      queue, seen = [owner], Set[owner]
      while (name = queue.shift)
        candidate = "#{name}::#{raw}"
        return candidate if name != owner && candidate != except && @modules.key?(candidate)

        parent, includes, prepends = @links.of([name, :instance])
        above = [*prepends&.reverse, *includes&.reverse, *([parent] if parent)].map(&:first)
        queue = above.select { |other| seen.add?(other) } + queue
      end
    end

    def connect(edges, ends)
      @unknown = {}
      @links = Links.new({}, {}, {})
      @deferred = Hash.new { |h, k| h[k] = [] }
      edges.zip(ends) { |(_, kind, raw, parents), (owner, target)| add_edge(owner, kind, target, raw, parents) if owner }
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
                                  classes = hosts.select { |host| @modules[host] == :class }
                                  first, *rest = topmost(classes).map { |host| lineage(host) }
                                  first&.select { |mod| rest.all? { |lineage| lineage.include?(mod) } }
                                end || Set.new
    end

    # Leave out classes that inherit from another, whose lineage theirs includes.
    def topmost(classes)
      all = classes.to_set
      classes.reject { |name| LEVELS.all? { |level| all.include?(prolonged([name, level])&.first) } }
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
      results = if site.via == :super
                  heads(key).filter_map { |child| lookup(child, site) }.uniq(&:object_id)
                else
                  below(dependents, site)
                end
      if results.empty? && site.kind == :method && site.via != :super
        fallback = @definitions.dig(["Object", :instance], site.name)
        results << fallback if fallback
      end
      results
    end

    # Without parents the edge is known from a pack and matters only if the project reopens its target.
    def add_edge(owner, kind, target, raw, parents)
      unless target
        return unless parents
        (@unknown[owner] ||= []) << raw unless %w[Object BasicObject Kernel].include?(raw) || @runtime.key?([owner, :instance])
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
        start = Resolver.find(@modules, prefix, site.parents)
        if (start.nil? || start == prefix) && !site.parents.empty?
          start = chain([site.parents.first, :instance]).map { |owner, _| "#{owner}::#{prefix}" }
                                                        .find { |name| @modules.key?(name) } || start
        end
        return [] unless start
      end
      chain([start, :instance]).each do |owner, _|
        found = constant(owner, name)
        return [found] if found
      end
      separator.empty? ? [constant("", name)].compact : []
    end

    def constant(owner, name) = @definitions.dig([owner, :constant], name)

    # The keys below key, leaving out those whose chain only adds to the front of another's. What
    # follows key on such a chain is the same.
    def heads(key)
      @heads ||= {}
      @heads[key] ||= begin
        keys = children(key)
        keys.reject { |child| (parent = prolonged(child)) && keys.include?(parent) }
      end
    end

    # The superclass key whose chain key's own chain only adds to the front of, if any.
    def prolonged(key)
      @prolonged ||= {}
      @prolonged.fetch(key) do
        parent = @links.parents[key]
        @prolonged[key] = (parent if parent && chain(key).last(chain(parent).size) == chain(parent))
      end
    end

    # Declarations that a lookup from any of keys finds.
    def below(keys, site)
      holders = @holders.fetch(site.name, nil) or return []
      return keys.filter_map { |key| lookup(key, site) }.uniq(&:object_id) if keys.size <= holders.size

      # Few modules declare the name, so ask of each whether some key finds it.
      keys = keys.to_set unless keys.is_a?(Set)
      holders.filter_map do |holder|
        next @definitions[holder][site.name] if site.kind == :method && first?(holder) && keys.include?(holder)

        users = children(holder)
        fewer, more = users.size < keys.size ? [users, keys] : [keys, users]
        decl = @definitions[holder][site.name]
        decl if fewer.any? { |key| more.include?(key) && lookup(key, site).equal?(decl) }
      end
    end

    # Whether nothing is prepended to the module.
    def first?(key) = chain(key).first == key

    # Methods come from the nearest ancestor, variables from the farthest.
    def lookup(key, site)
      name = site.name
      holders = @holders.fetch(name, nil) or return
      chain = chain(key)
      if holders.size < chain.size
        holders = holders.select { |holder| holder == key || children(holder).include?(key) }
        return if holders.empty?
        return @definitions[holders.first][name] if holders.size == 1 && site.via != :super
      end
      if site.via == :super
        position = chain.index([site.owner, site.level]) or return
        chain = chain.drop(position + 1)
      elsif site.kind != :method
        chain = chain.reverse_each
      end
      found = chain.find { |ancestor| @definitions.fetch(ancestor, nil)&.key?(name) }
      @definitions[found][name] if found
    end
  end
end
