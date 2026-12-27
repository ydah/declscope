# frozen_string_literal: true

module Declscope
  class Resolver
    # What Ruby gives every object. Code that calls one does not mean a method that a class below defines.
    BUILTIN = %w[
      Array Complex Float Hash Integer Pathname Rational String abort at_exit autoload binding caller caller_locations
      catch eval exec exit exit! fail fork format gets global_variables lambda load local_variables loop open p pp print
      printf proc putc puts raise rand readline readlines require require_relative select sleep spawn sprintf srand
      syscall system test throw trap warn
    ].to_set.freeze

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
    # Returns [module, modules reached, front] for each chain or kind of module that changed. Those
    # reached were or are on its chains. A class that came or went and only adds a front to its
    # superclass's chains has that front.
    def restructure(modules, edges)
      if @shared
        @chains, @children, @shared = @chains.dup, @children.transform_values(&:dup), false
      end
      old_modules, old, old_unknown = @modules, @links, @unknown
      read_edges(modules, edges)
      forget
      @related = @heads = @prolonged = nil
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
      changes = before.filter_map do |key, chain|
        owner = key.first
        if modules.key?(owner) != old_modules.key?(owner)
          kinds, links, unknown = chain ? [old_modules, old, old_unknown] : [modules, @links, @unknown]
          chain ||= chain(key)
          parent = links.parents[key]
          front = front(chain, before.fetch(parent, nil) || chain(parent)) if parent && kinds[parent.first] == :class
          front = nil if front&.any? { |name| unknown.key?(name) || modules[name] == :external }
          [owner, chain.map(&:first), front]
        elsif chain && chain != chain(key)
          [owner, (chain + chain(key)).map(&:first), nil]
        end
      end
      # What a mixin descends from depends on which of its includers are classes.
      modules.each { |name, kind| changes << [name, [], nil] if old_modules.fetch(name, kind) != kind }
      # It joins both levels of an includer, so a front on one level only is no use.
      whole = changes.filter_map { |owner, _, front| owner if front.nil? }.to_set
      changes.map! do |owner, chain, front|
        next [owner, chain, front] unless whole.include?(owner)

        [owner, chain | LEVELS.flat_map { |level| chain([owner, level]).map(&:first) }, nil]
      end
      # Copies share these, so leave out what changed instead of deleting it.
      @lineage = @lineage&.except(*changes.map(&:first))
      @hosts_lineage = @hosts_lineage&.except(*changes.flat_map { |_, chain, front| front || chain }.uniq)
      changes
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
      inherited = parent ? chain(parent) : []
      # Like Ruby, include skips a module that the superclass has, and prepend does not.
      behind = includes.to_a.each_with_object([]) { |mod, own| insert_chain(own, chain(mod) - inherited) }
      front = prepends.to_a.each_with_object([]) { |mod, own| insert_chain(own, chain(mod)) }
      @walking.delete(key)
      @chains[key] = [*front, key, *behind, *inherited].uniq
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

    # Modules that owner's hooks mix into the modules that take it.
    def handed_over(owner) = HOOKS.each_value.flat_map { |hook| @deferred.fetch([owner, hook], []).map(&:last) }

    def related(decl)
      key = [decl.owner, decl.level]
      @related ||= {}
      return @related[key] ||= around(key) unless decl.kind == :cvar

      @related[[decl.owner, :cvar]] ||= around([decl.owner, :instance]).map { |owner, _| [owner, :singleton] }.uniq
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
    # The hook that each way to take a mixin calls.
    HOOKS = { include: :included, prepend: :prepended, extend: :extended }.freeze
    private_constant :LEVELS, :HOOKS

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
      @deferred = {}
      # What the hooks do comes first, because an edge to a mixin also runs its hook.
      edges.zip(ends).partition { |(_, kind), _| kind.is_a?(Array) }.each do |group|
        group.each { |(_, kind, raw, parents), (owner, target)| add_edge(owner, kind, target, raw, parents) if owner }
      end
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

    def around(key) = (chain(key) + children(key).flat_map { |child| chain(child) }).uniq

    # A class variable belongs to a class or a mixin above the code, whatever object runs it.
    def class_variable(site)
      owner, = chain([site.owner, :instance]).reverse_each.find { |name, _| @definitions.dig([name, :singleton], site.name) }
      owner ? [@definitions[[owner, :singleton]][site.name]] : []
    end

    def resolve_member(site)
      return class_variable(site) if site.kind == :cvar

      key = [site.owner, site.level]
      if site.via == :included
        dependents = children([site.owner, :instance]).map { |child, _| [child, :singleton] }
      else
        found = lookup(key, site)
        return [found] if found

        dependents = site.kind == :method && BUILTIN.include?(site.name) ? [] : children(key)
      end
      results = if site.via == :super
                  heads(key).filter_map { |child| lookup(child, site) }.uniq(&:object_id)
                else
                  below(dependents, site)
                end
      # A DSL of the project's own may run such a block on the class.
      results = below([[site.owner, :singleton], *children([site.owner, :singleton])], site) if results.empty? && site.via == :block
      if results.empty? && site.kind == :method && site.via != :super
        fallback = %w[Object Kernel].filter_map { |owner| @definitions.dig([owner, :instance], site.name) }.first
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
      when Array
        hook, relation = kind
        (@deferred[[owner, hook]] ||= []) << [relation, target]
      when :superclass
        %i[instance singleton].each { |side| @links.parents[[owner, side]] = [target, side] }
      else mix(owner, kind, target)
      end
    end

    # The modules that chain adds before rest, if it ends with rest.
    def front(chain, rest) = (chain.first(chain.size - rest.size).map(&:first) if chain.last(rest.size) == rest)

    def link(table, key, target) = (table[key] ||= []) << target

    # Then a concern extends what takes it with its ClassMethods, and its hook runs.
    def mix(owner, relation, mod, seen = Set[[relation, mod]])
      table = %i[prepend extend_first].include?(relation) ? @links.prepends : @links.includes
      onto = %i[include prepend].include?(relation) ? :instance : :singleton
      link(table, [owner, onto], [mod, :instance])
      if onto == :instance && @modules.key?(class_methods = "#{mod}::ClassMethods")
        link(@links.includes, [owner, :singleton], [class_methods, :instance])
      end
      @deferred.fetch([mod, HOOKS[relation]], nil)&.each do |further, target|
        mix(owner, further, target, seen) if seen.add?([further, target])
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
        start = site.parents.first || "Object"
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
      # Unlike a method, a constant of the module itself comes before that of a prepended one.
      own = constant(start, name)
      return [own] if own

      chain([start, :instance]).each do |owner, _|
        found = constant(owner, name)
        return [found] if found
      end
      return [] unless separator.empty?

      found = constant("", name) || extended_constant(site, name)
      [found].compact
    end

    # In class << self, constants of the modules that extend the class are in reach.
    def extended_constant(site, name)
      return unless site.level == :singleton && !site.parents.empty? && @holders.key?(name)

      chain([site.parents.first, :singleton]).each do |owner, side|
        found = constant(owner, name) if side == :instance
        return found if found
      end
      nil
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
      found = {}
      holders.filter_map do |holder|
        next @definitions[holder][site.name] if site.kind == :method && first?(holder) && keys.include?(holder)

        users = children(holder)
        fewer, more = users.size < keys.size ? [users, keys] : [keys, users]
        decl = @definitions[holder][site.name]
        decl if fewer.any? { |key| more.include?(key) && lookup_once(key, site, found).equal?(decl) }
      end
    end

    # A class whose own part of the chain does not declare the name finds what its superclass does.
    def lookup_once(key, site, found)
      found.fetch(key) do
        parent = prolonged(key)
        own = chain(key).first(chain(key).size - chain(parent).size) if parent
        plain = own&.none? { |ancestor| @definitions.fetch(ancestor, nil)&.key?(site.name) }
        found[key] = plain ? lookup_once(parent, site, found) : lookup(key, site)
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
      found = chain.find { |ancestor| @definitions.fetch(ancestor, nil)&.key?(name) } or return
      found = prepended_variable(found, name) || found if site.kind == :ivar && !first?(found)
      @definitions[found][name]
    end

    # A prepended module shares its variables with the class as an included one does.
    def prepended_variable(key, name)
      chain(key).take_while { |ancestor| ancestor != key }.reverse_each.find { |ancestor| @definitions.fetch(ancestor, nil)&.key?(name) }
    end
  end
end
