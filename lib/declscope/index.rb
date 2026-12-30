# frozen_string_literal: true

require "prism"
require "set"
require_relative "packs"
require_relative "index/facts"
require_relative "index/collector"
require_relative "resolver"

module Declscope
  module Site
    def line = location.start_line
    def column = location.start_column
  end

  Declaration = Struct.new(:kind, :owner, :name, :level, :visibility, :file, :location, :start, :parents, :hider) do
    include Site
  end

  # evidence lists "static" for a use read from syntax and "observed" for one recorded by a trace.
  UseSite = Struct.new(:kind, :owner, :name, :level, :file, :location, :via, :evidence) do
    include Site
    def static? = evidence.include?("static")
  end

  STATIC = ["static"].freeze

  class Index
    # excluded: names in files outside the analysis, by path. They may refer to any declaration.
    def initialize(sources, excluded: {}, evidence: nil)
      build(sources, excluded, evidence)
    end

    # A copy moves on by itself. Declarations change in place, so the copy gets its own, and
    # everything that refers to them follows.
    def initialize_copy(_)
      super
      copies = {}.compare_by_identity
      @definitions = @definitions.transform_values do |own|
        own.transform_values { |decl| copies[decl] = decl.dup }
      end
      @uses = @uses.each_with_object({}.compare_by_identity) { |(decl, uses), copy| copy[copies[decl]] = uses.dup }
      @targets = @targets.transform_values { |decls| decls.map { |decl| copies[decl] } }
      @holders = @holders.transform_values(&:dup)
      @member_paths, @possible, @called, @dynamic, @missed = [@member_paths, @possible, @called, @dynamic, @missed].map(&:dup)
      @declarations = nil
      @resolver = @resolver.copy(@definitions, @holders)
    end

    # Whether the index already describes these sources.
    def current?(sources, excluded)
      sources.size == @files.size && excluded.size == @excluded.size &&
        sources.all? { |file| @files[file.path].equal?(file) && @identities[file.path] == file.identity } &&
        excluded.all? { |path, names| @excluded[path].equal?(names) }
    end

    # Bring the index to a later set of sources, redoing only what the difference reaches.
    # Returns the paths whose declarations, uses or relations may have changed, or :all.
    def update(sources, excluded)
      previous, @files = @files, sources.to_h { |file| [file.path, file] }
      changed = (previous.keys | @files.keys).select do |path|
        old, new = previous[path], @files[path]
        !old.equal?(new) || @identities[path] != new.identity
      end
      renamed = changed.any? { |path| @files[path] && @identities[path] && @identities[path] != @files[path].identity }
      possible, dynamic = recount(previous, changed, excluded)
      return Set.new if changed.empty? && possible.empty?

      @identities = @files.transform_values(&:identity)
      @blocked = @ties = @reserved = @computing = @variables = @strays = @adrift = @lost = @scattered = @declarations = nil
      @loose, @computed, @opposites = {}, {}, {}
      dirty = changed.to_set
      relink = changed.to_set
      names = replay_changed(previous, changed, dirty, relink)
      moved, reached = restructure(previous, changed, names)
      @resolver.forget unless names.empty?
      unless names.empty? && reached.empty?
        segments = moved.to_set { |owner| owner.rpartition("::").last }
        @files.each do |path, file|
          facts = file.facts
          relink << path if facts.names.intersect?(names) || facts.owners.intersect?(reached) ||
                            facts.prefixes.intersect?(segments)
        end
        reached.each { |owner| declared_by(owner) { |decl| dirty << decl.file.path } }
      end
      relink(relink, dirty, all: renamed || !reached.empty?)
      [*names, *possible].each { |name| @holders[name]&.each { |key| dirty << @definitions[key][name].file.path } }
      dynamic ? :all : dirty
    end

    # Whether a file has a definition of its own of the member.
    def defined_in?(file, decl)
      file.facts.members[[decl.owner, decl.level, decl.name]]&.any? { |event, _| event == :declare } || false
    end

    # Whether the constructor of the class in a file sets the variable.
    def constructed_in?(file, decl)
      file.facts.members[[decl.owner, decl.level, decl.name]]&.any? { |event, _, initializer| event == :declare && initializer } || false
    end

    def file(path) = @files[path]

    # Any object has the methods of the top level, but only of files that are loaded.
    def uses(declaration)
      uses = @uses.fetch(declaration, [])
      file = declaration.file
      if declaration.owner == "Object" && declaration.kind != :constant
        uses.select { |use| file.serves?(use.file) || !use.static? || use.evidence.size > 1 }
      elsif file.script?
        # Two programs may each have a class of the same name.
        uses.reject { |use| use.file.script? && use.file.path != file.path }
      else
        uses
      end
    end

    def ancestors(owner) = @resolver.chain([owner, :instance]).map(&:first)
    def mixin?(decl) = @modules[decl.owner] == :module
    def module?(name) = @modules.fetch(name, :external) != :external
    def modules = @modules.filter_map { |name, kind| name unless kind == :external }
    def chain(owner, level) = @resolver.chain([owner, level])
    def children(owner, level) = @resolver.children([owner, level])
    def descends?(owner, ancestor) = owner != ancestor && @resolver.lineage(owner).include?(ancestor)
    def handed_over(owner) = @resolver.handed_over(owner)
    def relation(owner, holder) = @resolver.relation(owner, holder)

    # Files that define or reopen each module.
    def module_files
      files = Hash.new { |h, k| h[k] = [] }
      @files.each { |path, file| file.facts.modules.each { |name, _| files[name] << path } }
      files
    end

    # Methods pack macros claim to generate.
    def claims = @files.each_value.flat_map { |file| file.facts.claims }

    # Every declaration, by path and position.
    def declarations = @declarations ||= @files.each_key.flat_map { |path| declarations_in(path) }

    def declarations_in(path)
      file = @files[path]
      own = file.facts.members.each_key.filter_map do |owner, level, name|
        decl = @definitions.dig([owner, level], name)
        decl if decl && decl.file.equal?(file)
      end
      own |= @added.fetch(path, []) unless @added.empty?
      own.sort_by { |d| [d.location.start_offset, d.name, d.level] }
    end

    # Declarations of other files, or of its own, that a file uses.
    def targets(path) = @targets.fetch(path, [])

    def dynamic?(owner) = %i[all method public_method ivar cvar constant].any? { |kind| computing.key?([owner, kind]) }

    def uncertain?(decl)
      @possible.key?(decl.name) || (@called.key?(decl.name) && open?(decl)) || computed?(decl)
    end

    # Ruby calls these on an object even if they are private, the second list on errors.
    IMPLICIT = %w[
      to_a to_ary to_c to_f to_hash to_i to_int to_io to_open to_path to_proc to_r to_regexp to_s to_str
      coerce each hash inspect instance_variables_to_inspect
    ].to_set.freeze
    ERROR = %w[exception message detailed_message backtrace set_backtrace].to_set.freeze
    private_constant :IMPLICIT, :ERROR

    # Whether Ruby itself may call the method.
    def implicit?(decl) = IMPLICIT.include?(decl.name) || (ERROR.include?(decl.name) && unknown_ancestors(decl).any?)

    # Whether a call on some object may reach it, as it is not private or a related module makes methods public
    # whose names it computes.
    def open?(decl)
      decl.visibility != :private || (decl.kind == :method && @resolver.related(decl).any? { |owner, _| @dynamic.key?([owner, :visibility]) })
    end

    # Whether code in the declaring module or a related one builds names at run time that may be this one.
    def computed?(decl, name = decl.name)
      return false if @dynamic.empty?

      open = decl.kind == :method && decl.visibility == :public
      ends = @computed.fetch([decl.owner, decl.level, decl.kind, open]) do |key|
        # public_send reaches neither private nor protected methods.
        kinds = [:all, decl.kind, *(:public_method if open)]
        @computed[key] = @resolver.related(decl).flat_map { |owner, _| kinds.flat_map { |kind| computing.fetch([owner, kind], []) } }.uniq
      end
      ends.any? { |first, last| first.nil? || (name.b.start_with?(first) && name.b.end_with?(last)) }
    end

    # How often the project calls the name on some object, which reaches no private method.
    def calls_on_objects(name) = @called.fetch(name, 0)

    def unknown_ancestors(decl)
      ancestors = chain(decl.owner, decl.level).map(&:first).take_while { |owner| owner != "Object" }
      @resolver.unknown(decl) | ancestors.reject { |owner| module?(owner) }
    end

    # Whether code outside the project, or none that is known, includes the mixin that declares it.
    def unknown_host?(decl) = decl.level == :instance && hostless?(decl.owner)

    # Whether a module related to the declaring one declares the same name.
    def overrides?(decl) = decl.kind == :method && !!twin(decl)

    # Whether uses of the variable may count for another declaration: that of a related module, or of
    # the other side of a module that extends itself.
    def shares?(decl) = %i[ivar cvar].include?(decl.kind) && (two_sided?(decl) || !!twin(decl))

    # Whether decl calls super and no source here has the method that it overrides.
    def overrides_unseen?(decl)
      decl.file.facts.references.any? do |ref|
        ref.via == :super && ref.name == decl.name && ref.owner == decl.owner && ref.level == decl.level && @resolver.resolve(ref).empty?
      end
    end

    # Uses of the methods that decl overrides. On an instance of its module they reach decl itself.
    def inherited_uses(decl)
      return [] unless decl.kind == :method

      key = [decl.owner, decl.level]
      @holders.fetch(decl.name).flat_map do |holder|
        next [] if holder == key || !@resolver.children(holder).include?(key)

        uses(@definitions[holder][decl.name]).select { |use| use.via != :super && @resolver.chain(key).include?([use.owner, use.level]) }
      end
    end

    # Every place, as [path, offset], where a declaration with this name or a resolved use of it is written.
    def mentions(name)
      @holders.fetch(name).flat_map do |owner, level|
        events = @member_paths.fetch([owner, level, name], []).flat_map do |path|
          @files[path].facts.members[[owner, level, name]].map do |event, value, location|
            [@files[path], event == :declare ? value.location : location]
          end
        end
        events + uses(@definitions[[owner, level]][name]).map { |use| [use.file, use.location] }
      end.select { |file, location| location.slice(file.content) == name }.to_set { |file, location| [file.path, location.start_offset] }
    end

    def renamable?(decl, new_name)
      return false if uncertain?(decl) || computed?(decl, new_name) || @possible.key?(new_name) || @called.key?(new_name) || blocked.include?(decl.name)
      return false if reserved.include?(new_name) || @resolver.unknown(decl).any? || builtin?(decl)
      return false if @evidence&.defined_names(decl.owner)&.include?(new_name)
      return false if two_sided?(decl) || twin(decl) || restated(decl) || strays.include?(decl.name)
      return false if (loose?(decl.owner) && @lost.include?(decl.name)) || unseen?(decl)
      return false if decl.kind == :constant && @modules.key?([decl.owner, decl.name].reject(&:empty?).join("::"))

      if decl.kind == :constant
        @constant_names ||= @definitions.select { |(_, level), _| level == :constant }.flat_map { |_, own| own.keys }.tally
        return false if @constant_names.key?(new_name) || @constant_names.fetch(decl.name, 0) > 1
      end

      @resolver.related(decl).none? { |key| @definitions.dig(key, new_name) }
    end

    # Why syntax cannot tell whether other code refers to the declaration.
    def rename_doubt(decl)
      place = suspects(decl).first
      return "#{place} may also refer to it in a way that syntax cannot resolve" if place

      "code in #{decl.owner} or a related module refers to names it computes" if computed?(decl)
    end

    # The places that have the name in a way that syntax cannot resolve.
    def suspects(decl)
      open, loose, strangers = open?(decl), loose?(decl.owner), strangers(decl)
      built = building(decl.name) if unseen?(decl)
      Enumerator.new do |places|
        @files.each_value do |file|
          known = strangers.select { |other| other.file.equal?(file) }.map { |other| other.location.start_line }
          file.facts.references.each do |ref|
            next unless ref.base == decl.name && (stray?(ref) || (loose && @resolver.resolve(ref).empty?))

            known.concat(ref.positions.each_slice(4).map { |_, _, line, _| line })
          end
          literal = file.facts.possible.include?(decl.name) || (open && file.facts.called.key?(decl.name))
          lines = literal ? literal_lines(file, decl.name, open) : []
          places << file.path if literal && lines.empty?
          file.content.b.scan(built) { lines |= [$~.pre_match.count("\n") + 1] } if built
          (known | lines).sort.each { |line| places << "#{file.path}:#{line}" }
        end
        @excluded.each { |path, names| places << path if names.include?(decl.name) }
      end
    end

    # Whether no use of a method or constant is known, as of one that a framework calls by a name it builds.
    def unseen?(decl) = %i[method constant].include?(decl.kind) && uses(decl).empty?

    # Matches text that puts together a name with the same start, as "fetch_#{model}" and "fetch_" + model do for fetch_board.
    def building(name)
      starts = name.b.gsub("_").filter_map { $~.pre_match + "_" unless $~.pre_match.size < 2 }
      /(?<![\w\x80-\xff])#{Regexp.union(starts)}(?:\#\{|["'])/n if starts.any?
    end

    # Why giving the declaration another name could miss a reference or change what other code
    # refers to, or nil. Unlike renamable? it looks only at code that the declaration can reach.
    def rename_obstacle(decl, new_name)
      old = decl.name
      related = @resolver.related(decl)
      return "both #{decl.owner} and what includes it have #{old}, and they may be the same variable" if two_sided?(decl)
      return "Ruby defines #{old} for every object, and a call may mean either" if builtin?(decl)
      return "Ruby itself calls #{old}" if implicit?(decl)
      return "it is a class or module" if decl.kind == :constant && @modules.key?([decl.owner, old].reject(&:empty?).join("::"))

      key = [decl.owner, decl.kind == :constant ? :constant : decl.level, old]
      declared = @member_paths.fetch(key, []).sum { |path| @files[path].facts.members[key].count { |event, _| event == :declare } }
      # Later assignments of a variable are uses.
      return "it is defined more than once" if declared > 1 && %i[method constant].include?(decl.kind)

      builtin = decl.level == :singleton ? Class : Object
      if decl.kind == :method && (builtin.method_defined?(new_name) || builtin.private_method_defined?(new_name))
        return "Ruby defines #{new_name} for every object"
      end

      return "code in #{decl.owner} or a related module computes names such as #{new_name}" if !computed?(decl) && computed?(decl, new_name)

      twin = relative(decl)
      return "#{twin.owner} defines it too" if twin

      restated = restated(decl)
      return "#{restated} gives it a visibility of its own" if restated

      owners = related.to_set(&:first)
      files = [decl, *uses(decl)].to_set(&:file).merge(visibility_sites(decl).map(&:first))
      return "an attribute or assignment ties it to #{partner(decl) || "another name"}" if tied?(decl, old)

      holder = related.find { |other| @definitions.dig(other, new_name) }
      holder ||= @holders[new_name]&.first if decl.kind == :constant
      return "#{holder.first.empty? ? "the top level" : holder.first} already has #{new_name}" if holder

      @files.each_value do |file|
        return "#{file.path} already uses #{new_name}" if files.include?(file) && file.facts.reserved.include?(new_name)

        file.facts.references.each do |ref|
          return "#{file.path} already uses #{new_name}" if ref.base == new_name && owners.include?(ref.owner)
          next unless ref.base == old
          return "#{file.path} reaches it through super" if ref.via == :super && owners.include?(ref.owner)

          found = @resolver.resolve(ref)
          return "a use in #{file.path} may reach another #{old}" if found.size > 1 && found.include?(decl)
        end
      end
      nil
    end

    # The location of the private_constant that hides a constant, if its file has one.
    def hiding(decl)
      return unless decl.kind == :constant && decl.visibility == :private

      event = decl.file.facts.members[[decl.owner, :constant, decl.name]]&.reverse_each&.find { |kind, value| kind == :visibility && value == :private }
      event&.last
    end

    # The method of a variable's name, or the variable of a method's, with its place.
    def partner(decl)
      bare = decl.name.delete_suffix("=")
      name = (bare.start_with?("@") ? [bare.delete("@"), "#{bare.delete("@")}="] : ["@#{bare}"]).find { |other| @definitions.dig([decl.owner, decl.level], other) }
      other = @definitions[[decl.owner, decl.level]][name] if name
      "#{other.name} at #{other.file.path}:#{other.line}" if other
    end

    # Where private :name and similar calls name the declaration, as [file, location].
    def visibility_sites(decl)
      key = [decl.owner, decl.kind == :constant ? :constant : decl.level, decl.name]
      @member_paths.fetch(key, []).flat_map do |path|
        file = @files[path]
        file.facts.members[key].filter_map { |kind, _, location| [file, location] if kind == :visibility }
      end
    end

    # Whether a mixin whose objects nothing here shows uses a member of that name.
    def adrift?(name)
      @adrift ||= @missed.each_value.with_object(Set.new) do |references, names|
        references.each { |ref| names << ref.base if loose?(ref.owner) }
      end
      @adrift.include?(name)
    end

    # Whether a macro in a related module takes the variable's name, as pattr_initialize :user does.
    def tied?(decl, name = "@#{decl.name.delete("@")}")
      @ties ||= @files.each_value.with_object({}) do |file, ties|
        file.facts.blocked.each { |owner, tied| (ties[tied] ||= Set.new) << owner }
      end
      owners = @ties[name]
      !owners.nil? && @resolver.related(decl).any? { |owner, _| owners.include?(owner) }
    end

    # The names of stray uses. @lost has those of uses without a declaration that may mean one in a mixin
    # that unknown code takes.
    def strays
      return @strays if @strays

      @lost = Set.new
      @strays = @missed.each_value.with_object(Set.new) do |references, names|
        references.each do |ref|
          @lost << ref.base
          names << ref.base if stray?(ref)
        end
      end
    end

    private

    # The ends of the names that code computes, by owner and kind.
    def computing = @computing ||= @dynamic.keys.group_by { |key| key.first(2) }.transform_values { |keys| keys.map { |key| key.drop(2) } }

    def builtin?(decl) = decl.kind == :method && Resolver::BUILTIN.include?(decl.name)

    # Another module that names the inherited method in a call such as public :name.
    def restated(decl)
      @resolver.related(decl).find { |key| key != [decl.owner, decl.level] && @member_paths.key?([*key, decl.name]) }&.first
    end

    # The lines that have the name and are not known to refer to a declaration.
    def literal_lines(file, name, open)
      known, word = mentions(name), /(?<![\w@$])#{Regexp.escape(name)}(?!\w)/
      named, worded = [], []
      Source.parse(file.content).value.breadth_first_search do |node|
        case node
        when Prism::CallNode
          named << node if (open || node.receiver.nil?) && node.name.name == name && !known.include?([file.path, node.message_loc&.start_offset])
        when Prism::DefNode, Prism::InstanceVariableWriteNode
          named << node if node.name.name == name && !known.include?([file.path, node.name_loc.start_offset])
        when Prism::InstanceVariableReadNode
          named << node if node.name.name == name && !known.include?([file.path, node.location.start_offset])
        when Prism::SymbolNode
          named << node if node.unescaped == name && !known.include?([file.path, node.value_loc&.start_offset])
        when Prism::StringNode
          text = node.unescaped.scrub
          if text == name || text.scan(Collector::MENTION).any? { |found| found.include?(name) } then named << node
          elsif text.match?(word) then worded << node
          end
        end
        false
      end
      # Only in a string that runs as code does every word count.
      (named.empty? ? worded : named).map { |node| node.location.start_line }.uniq.sort
    end

    # Whether the use may run on an object of any class: nothing sets a variable where it is read, or
    # a mixin calls a method that no class known to include it has, or a callback's block does, or
    # a class method calls one that instances have or the other way round, as in a block that runs on them.
    def stray?(ref)
      return false unless ref.kind == :ivar || (ref.kind == :method && @holders.key?(ref.base))

      @resolver.resolve(ref).empty? &&
        (ref.kind == :ivar || ref.via == :block || loose?(ref.owner) || opposite?(ref.owner, ref.level, ref.base))
    end

    # Whether instances of the classes on which such a method of the module runs have the method,
    # or for a method of instances their classes.
    def opposite?(owner, level, name)
      reached = @opposites[[owner, level]] ||= begin
        kin = children(owner, :instance).map(&:first)
        sides = children(owner, level).filter_map { |host, side| [host, :instance] if side == :singleton }
        sides.concat(level == :singleton ? kin.map { |host| [host, :instance] } : [owner, *kin].map { |host| [host, :singleton] })
        sides.each_with_object(Set.new.compare_by_identity) { |(host, side), all| all.merge(chain(host, side)) }.to_set(&:itself)
      end
      @holders.fetch(name, []).any? { |key| reached.include?(key) }
    end

    # Whether nothing here shows some of the objects that have the module.
    def loose?(name)
      return false unless @modules[name] == :module

      @loose.fetch(name) do
        @loose[name] = hostless?(name) || children(name, :instance).any? { |host, _| scattered.include?(host) }
      end
    end

    # Whether objects that the project does not show may have the module.
    def hostless?(name)
      @modules[name] == :module && children(name, :instance).any? do |host, _|
        !module?(host) || (@modules[host] == :module && children(host, :instance).size < 2)
      end
    end

    def scattered
      @scattered ||= @files.each_value.with_object(Set.new) do |file, names|
        file.facts.scattered.each { |raw, nesting| names << Resolver.find(@modules, raw, nesting) }
      end
    end

    # Another declaration of the name that may meet this one in an object.
    def twin(decl) = relative(decl) || strangers(decl).first

    # One in a related module, or with both in classes of an extension.
    def relative(decl)
      related = @resolver.related(decl)
      namesakes(decl).find { |other| related.include?([other.owner, other.level]) || (native?(decl.owner) && native?(other.owner)) }
    end

    # Those that meet it only if unknown code includes the mixin of either.
    def strangers(decl)
      loose_member?(decl) ? namesakes(decl) : namesakes(decl).select { |other| loose_member?(other) }
    end

    def namesakes(decl) = @holders.fetch(decl.name).map { |key| @definitions[key][decl.name] }.reject { |other| other.equal?(decl) }

    def loose_member?(decl) = decl.level == :instance && loose?(decl.owner)

    # Whether an extension names the module, as it does to define it. The superclass shows only there.
    def native?(name)
      @native ||= @excluded.select { |path, _| Project::NATIVE.include?(File.extname(path)) }.each_value.reduce(Set.new, :merge)
      @native.include?(name[/\w+\z/])
    end

    # Whether a module uses the variable in its singleton and its instance methods. module_function
    # and extend self run the latter on the module itself.
    def two_sided?(decl)
      return false unless decl.kind == :ivar && mixin?(decl)

      @variables ||= @files.each_value.with_object(Set.new) do |file, variables|
        file.facts.references.each { |ref| variables << [ref.owner, ref.level, ref.name] if ref.kind == :ivar && @modules[ref.owner] == :module }
      end
      %i[instance singleton].all? { |level| @variables.include?([decl.owner, level, decl.name]) }
    end

    LEVELS = { "instance" => :instance, "singleton" => :singleton }.freeze

    def build(sources, excluded, evidence)
      @evidence = evidence
      @files = sources.to_h { |file| [file.path, file] }
      @identities = @files.transform_values(&:identity)
      @loose, @computed, @opposites = {}, {}, {}
      @definitions = {}
      # The [owner, level] of every declaration with a name.
      @holders = {}
      @uses = {}.compare_by_identity
      @targets = {}
      # The references of each file whose name has a declaration, though none that they reach.
      @missed = {}
      @added = {}
      # Files with events about a member, in path order.
      @member_paths = {}
      @files.each { |path, file| file.facts.members.each_key { |key| (@member_paths[key] ||= []) << path } }
      @member_paths.each_key { |key| replay(key) }
      @possible, @called, @dynamic, @excluded = {}, {}, {}, {}
      recount({}, @files.keys, excluded)
      @modules, edges = structure
      @runtime = evidence ? evidence.fresh_modules(module_files) : {}
      apply_runtime
      @resolver = Resolver.new(@modules, edges, @definitions, @holders, runtime: runtime_chains)
      @files.each_key { |path| link(path) }
      observe if evidence
    end

    def structure
      modules = {}
      edges = []
      @files.each_value do |file|
        file.facts.modules.each { |name, kind| modules[name] = kind }
        edges.concat(file.facts.edges)
      end
      externals(modules, edges).each { |name| modules[name] = :external }
      [modules, edges]
    end

    # Modules outside the project that it adds mixins to, as in ActiveRecord::Base.include Auditing.
    def externals(modules, edges)
      edges.filter_map do |owner, _, _, parents|
        next unless owner.is_a?(Array) && Resolver.find(modules, owner.first, parents).nil?

        first, separator, rest = owner.first.delete_prefix("::").partition("::")
        next if %w[Object BasicObject Kernel].include?(first)
        # A single name inside another module may belong to it, which nothing here can tell.
        next if separator.empty? && !parents.empty? && !owner.first.start_with?("::")

        "#{Resolver.find(modules, first, parents) || first}#{separator}#{rest}"
      end
    end

    # Count the names and owners that possible uses, calls on objects or dynamic uses mention. Returns the names that
    # appeared or vanished, and whether any dynamic owner did.
    def recount(previous, changed, excluded)
      names, called, owners = Array.new(3) { Hash.new(0) }
      changed.each do |path|
        [[previous[path], -1], [@files[path], 1]].each do |file, step|
          next unless file

          file.facts.possible.each { |name| names[name] += step }
          file.facts.called.each { |name, count| called[name] += step * count }
          file.facts.dynamic.each { |owner| owners[owner] += step }
        end
      end
      (@excluded.keys | excluded.keys).each do |path|
        next if @excluded[path].equal?(excluded[path])

        @excluded[path]&.each { |name| names[name] -= 1 }
        excluded[path]&.each { |name| names[name] += 1 }
      end
      @excluded = excluded
      @native = nil
      [flips(@possible, names) | flips(@called, called), !flips(@dynamic, owners).empty?]
    end

    def flips(counts, steps)
      steps.filter_map do |key, step|
        next if step.zero?

        before = counts.fetch(key, 0)
        after = before + step
        after.zero? ? counts.delete(key) : counts[key] = after
        key if before.zero? || after.zero?
      end
    end

    # Replay every member the changed files mention. Returns the names that gained or lost a declaration.
    def replay_changed(previous, changed, dirty, relink)
      keys = Set.new
      changed.each do |path|
        old, new = previous[path], @files[path]
        next if old.equal?(new)

        before, after = [old, new].map { |file| file ? file.facts.members : {} }
        before.each_key do |key|
          keys << key
          next if after.key?(key)

          paths = @member_paths[key] - [path]
          paths.empty? ? @member_paths.delete(key) : @member_paths[key] = paths
        end
        after.each_key do |key|
          keys << key
          next if before.key?(key)

          @member_paths[key] = [*@member_paths[key], path].sort
        end
      end
      keys.each_with_object(Set.new) do |key, names|
        from = @definitions.dig(key.first(2), key.last)&.file&.path
        change = replay(key)
        next unless change

        names << key.last if change == :presence
        @constant_names = nil if change == :presence
        to = @definitions.dig(key.first(2), key.last)&.file&.path
        dirty << from if from
        dirty << to if to
        # A use at the declaration itself does not count, so a move changes both files' uses.
        relink.merge([from, to].compact) if from != to
      end
    end

    # Decide which declaration a member has. The declaration object survives while the member
    # exists, so resolutions stay valid. Returns :presence, :content or nil.
    def replay(key)
      owner, level, name = key
      winner = visibility = pending = hider = nil
      initialized = false
      @member_paths.fetch(key, []).each do |path|
        file = @files[path]
        file.facts.members[key].each do |event, value, initializer|
          if event == :visibility
            winner ? visibility = value : pending = value
            hider = path if level == :constant
            next
          end
          replace = case value.kind
                    when :constant then winner.nil?
                    when :method then true
                    else
                      first = initializer && !initialized
                      initialized ||= initializer
                      first || winner.nil?
                    end
          winner, visibility = [file, value], value.visibility if replace
        end
      end
      own = @definitions[[owner, level]] ||= {}
      existing = own[name]
      unless winner
        return unless existing

        own.delete(name)
        @uses.delete(existing)
        @holders[name].delete([owner, level])
        @holders.delete(name) if @holders[name].empty?
        return :presence
      end
      file, template = winner
      visibility = pending || visibility
      hider = nil unless visibility == :private
      unless existing
        own[name] = template.dup.tap { |decl| decl.file, decl.visibility, decl.hider = file, visibility, hider }
        hold(name, [owner, level])
        return :presence
      end
      before = existing.to_a
      template.each_pair { |field, value| existing[field] = value }
      existing.file, existing.visibility, existing.hider = file, visibility, hider
      :content unless before.zip(existing.to_a).all? { |a, b| a.equal?(b) || (!a.is_a?(Source) && a == b) }
    end

    def hold(name, key) = (@holders[name] ||= []) << key

    # Rebuild the ancestor chains if a changed file shapes them. Returns the owners whose chain
    # changed, and those together with every module on such a chain, before or after. A use in a
    # module may resolve through any module below it. A new or lost module at the end of a chain
    # changes that only for the names its front declares, which it adds to names.
    def restructure(previous, changed, names)
      # A file without modules is like none.
      shapes = [previous, @files].map { |files| changed.map { |path| files[path]&.facts&.structure || [[], []] } }
      return [Set.new, Set.new] if shapes.first == shapes.last

      @modules, edges = structure
      moved, reached = Set.new, Set.new
      @resolver.restructure(@modules, edges).each do |owner, chain, front|
        moved << owner
        next reached.merge(chain) if front.nil? || front.any? { |name| dynamic?(name) }

        reached.merge(front)
        front.product(%i[instance singleton]) { |key| @definitions[key]&.each_key { |name| names << name } unless key.first == owner }
      end
      [moved, reached]
    end

    # The methods that override decl.
    def redefinitions(decl)
      return unless decl.kind == :method

      below = @resolver.children([decl.owner, decl.level])
      @holders[decl.name]&.each do |key|
        other = @definitions[key][decl.name]
        yield other if !other.equal?(decl) && below.include?(key)
      end
    end

    def declared_by(owner)
      %i[instance singleton constant].each { |level| @definitions[[owner, level]]&.each_value { |decl| yield decl } }
      prefix, _, name = owner.rpartition("::")
      decl = @definitions.dig([prefix, :constant], name)
      yield decl if decl
    end

    def relink(paths, dirty, all:)
      before = {}.compare_by_identity
      paths.each do |path|
        @missed.delete(path)
        @targets.delete(path)&.each { |decl| before[decl] ||= @uses[decl] }
      end
      before.each { |decl, uses| @uses[decl] = uses.reject { |use| paths.include?(use.file.path) } if @uses.key?(decl) }
      paths.select { |path| @files.key?(path) }.sort.each do |path|
        link(path) { |decl| before[decl] ||= @uses[decl].dup }
      end
      before.each do |decl, uses|
        after = @uses[decl]
        if after && after.each_cons(2).any? { |a, b| a.file.path > b.file.path }
          after = @uses[decl] = after.group_by { |use| use.file.path }.sort_by(&:first).flat_map(&:last)
        end
        if all || uses != after
          dirty << decl.file.path
          redefinitions(decl) { |other| dirty << other.file.path }
        end
        @uses.delete(decl) if after && after.empty?
      end
    end

    # Add a file's uses to the declarations they reach. Yields each reached declaration first.
    def link(path)
      file = @files[path]
      reached = {}.compare_by_identity
      file.facts.references.each do |ref|
        next unless @holders.key?(ref.base)

        found = @resolver.resolve(ref)
        (@missed[path] ||= []) << ref if found.empty?
        found.each { |decl| (reached[decl] ||= []) << ref }
      end
      return if reached.empty?

      kept = reached.filter_map do |decl, refs|
        at = decl.location.start_offset if decl.file.equal?(file)
        sites = refs.flat_map do |ref|
          ref.positions.each_slice(4).filter_map do |offset, length, line, column|
            next if offset == at

            UseSite.new(ref.kind, ref.owner, ref.name, ref.level, file, Location.new(offset, length, line, column, line),
                        ref.via, STATIC)
          end
        end
        next if sites.empty?

        sites = sites.sort_by.with_index { |site, i| [site.location.start_offset, i] } if refs.size > 1
        list = (@uses[decl] ||= [])
        yield decl if block_given?
        list.concat(sites)
        decl
      end
      @targets[path] = kept unless kept.empty?
    end

    # Names whose declarations are defined twice, reached through super or resolved ambiguously.
    def blocked
      @blocked ||= @files.each_value.with_object(Set.new) do |file, names|
        file.facts.blocked.each { |_, name| names << name }
        file.facts.members.each do |key, events|
          next unless %i[method constant].include?(@definitions.dig(key.first(2), key.last)&.kind)

          declared = events.count { |event, _| event == :declare }
          names << key.last if declared > 1 || (declared == 1 && duplicated?(key))
        end
        file.facts.references.each do |ref|
          names << ref.name if ref.via == :super || (@holders.key?(ref.base) && @resolver.resolve(ref).size > 1)
        end
      end
    end

    def duplicated?(key)
      paths = @member_paths[key]
      paths.size > 1 && paths.count { |path| @files[path].facts.members[key].any? { |event, _| event == :declare } } > 1
    end

    def reserved
      @reserved ||= @files.each_value.with_object(Set.new) do |file, names|
        names.merge(file.facts.reserved)
        file.facts.references.each { |ref| names << ref.name }
      end
    end

    # T1 wins for visibility, and adds methods only the runtime shows, such as define_method in a loop.
    def apply_runtime
      @runtime.each do |owner, data|
        data.fetch("methods").each do |key, (visibility, path, line)|
          level, name = key.split(" ", 2)
          level = LEVELS.fetch(level)
          decl = @definitions.dig([owner, level], name)
          if decl
            decl.visibility = visibility.to_sym
          elsif (file = @files[path]) && line && !file.packs.hook?(name.to_sym)
            location = line_location(file, line)
            decl = Declaration.new(:method, owner, name, level, visibility.to_sym, file, location, location, [])
            (@definitions[[owner, level]] ||= {})[name] = decl
            hold(name, [owner, level])
            (@added[path] ||= []) << decl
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
        file = @files[path]
        decl = @definitions.dig([owner, LEVELS.fetch(level)], name)
        next unless file && decl && !file.equal?(decl.file)

        uses = (@uses[decl] ||= [])
        if (use = uses.find { |u| u.file.equal?(file) && u.line == line })
          use.evidence = (use.evidence + ["observed"]).uniq
        else
          uses << UseSite.new(:method, enclosing_owner(file, line), name, decl.level, file,
                              line_location(file, line), :observed, ["observed"])
          @targets[path] = targets(path) | [decl]
        end
      end
    end

    def enclosing_owner(file, line)
      enclosing = declarations_in(file.path).select do |d|
        d.kind == :method && d.start.start_line <= line && d.start.end_line >= line
      end
      enclosing.max_by { |d| d.start.start_line }&.owner || "Object"
    end

    def line_location(file, line)
      @lines ||= {}.compare_by_identity
      offset = 0
      starts = @lines[file] ||= file.content.b.each_line.map { |text| [offset, text].tap { offset += text.bytesize } }
      start, text = starts.fetch(line - 1)
      text = text.chomp
      indent = text[/\A\s*/].bytesize
      Location.new(start + indent, text.bytesize - indent, line, indent, line)
    end
  end
end
