# frozen_string_literal: true

require "pathname"

module Declscope
  class Subject
    DEFAULTS = { method: "private_methods", constant: "private_constants",
                 ivar: "instance_variables", cvar: "instance_variables" }.freeze
    # Most declarations have no directive and no use outside, so they share this.
    NONE = [].freeze
    private_constant :NONE
    attr_reader :decl, :uses, :directives, :scope, :default, :outside
    attr_accessor :qualify
    # Every declaration with an anchor on this line. A directive above it binds to all of them.
    attr_writer :line

    def initialize(decl, uses, index)
      @decl = decl
      @uses = uses
      @index = index
      @directives = file.directives.empty? ? NONE : chain.flat_map { |_, line| file.directives.fetch(line, NONE) }
      @default = if decl.visibility == :private
                   Scope.parse(file.config.fetch("defaults").fetch(DEFAULTS.fetch(decl.kind)))
                 else
                   Scope::SHARED
                 end
      @scope = origin ? origin.scope : default
      @outside = uses.reject { |use| home?(use) }
      @outside = NONE if @outside.empty?
    end

    # Whether a use is in a namespace that declares it. The file whose private_constant hides a constant
    # has a part in that, and so has a file that defines the same method, or sets the same variable at
    # the top level, such as another script, or in a test class that only shares its name. Of two files
    # with a constructor that sets the variable, each has a class of its own or another version of it.
    # A method that overrides another without super has the variables that only these two use to itself.
    def home?(use)
      identity = use.file.identity
      use.file.equal?(file) || identity == file.identity || defined_at?(use) ||
        (!decl.hider.nil? && identity == @index.file(decl.hider)&.identity)
    end

    def defined_at?(use)
      return true if decl.kind == :ivar && [file, use.file].all? { |source| @index.constructed_in?(source, decl) }
      return true if decl.kind == :ivar && only_method && only_method == use.file.only_method(decl.name)

      (decl.kind == :method || (decl.kind == :ivar && (decl.owner == "Object" || (file.test? && use.file.test?)))) &&
        use.via != :super && @index.defined_in?(use.file, decl)
    end

    def only_method
      @only_method = file.only_method(decl.name) unless defined?(@only_method)
      @only_method
    end

    def accesses = @accesses ||= outside.empty? ? NONE : outside.map { |use| access(use) }
    # The uses outside that the scope does not admit.
    def crossing = scope.everyone? ? NONE : outside.reject.with_index { |_, i| scope.admits?(accesses[i]) }

    # The lines a directive may stand on, from the declaration out to the whole file.
    def chain
      hiding = @index.hiding(decl)
      [([nil, hiding.start_line] if hiding), [nil, decl.start.start_line], *decl.parents, [nil, nil]].compact
    end

    # Where a directive for this declaration alone goes. One above a class also reaches its body.
    def anchor = (@index.hiding(decl) if decl.kind == :constant && @index.module?(key)) || decl.start

    def needed = @needed ||= Scope.narrowest(line_accesses, max_names:, classic: classic?)

    # What a directive on this line must admit. In a test file it cannot name the test principal.
    def line_accesses = @line_accesses ||= nameable(@line ? @line.flat_map(&:accesses) : accesses)
    # The same with uses of overridden methods, which a scope may be written for.
    def line_reaches
      @line_reaches ||= nameable((@line || [self]).flat_map do |site|
        inherited = @index.inherited_uses(site.decl).reject { |use| use.file.identity == file.identity }
        site.accesses + inherited.map { |use| site.access(use) }
      end)
    end

    def nameable(accesses) = file.test? ? accesses.map { |access| access.with(from_test: false) } : accesses

    def file = decl.file
    def rules = file.config["rules"]
    def scopes = @scopes ||= directives.empty? ? NONE : directives.select(&:scope)
    def origin = scopes.first
    def fallback = scopes[1] ? scopes[1].scope : default
    def classic? = file.config["compat"] == "declscope"
    def max_names = rules.dig("scopes", "max_names")
    def admits?(use) = scope.admits?(access(use))

    # The narrowest scope inside the written one that still admits every use.
    def sufficient
      @sufficient ||= if classic? || (scope.classic? && fix_scope == "shared")
                        Scope.narrowest(line_reaches, classic: true)
                      else
                        scope.trim(line_reaches, max_names:)
                      end
    end

    # Whether nothing uses it, apart from a method calling itself.
    def idle?
      uses.all? { |use| use.via == :write || (decl.kind == :method && holds?(use)) }
    end

    # Whether a use is in the text of the declaration. attr_accessor :name reads @name where it
    # declares name, name= and perhaps others.
    def holds?(use)
      offset = use.location.start_offset
      use.file.equal?(file) && offset != decl.location.start_offset && offset.between?(decl.start.start_offset, decl.start.end_offset)
    end

    def surplus? = sufficient != scope && sufficient <= scope

    # The scope a boundary fix inserts.
    def insertion = fix_scope == "shared" ? Scope.narrowest(line_accesses, classic: true) : needed
    def fix_scope = rules.dig("scopes", "fix_scope")

    # The module whose lineage relation scopes follow. A class constant stands for its class.
    def holder
      @holder ||= decl.kind == :constant && @index.module?(key) ? key : decl.owner
    end

    def access(use)
      identity = use.file.identity
      relation = @index.relation(use.owner, holder)
      Access.new(Subject.principal(file, identity), home?(use), use.file.test?,
                 relation == :descendant, relation == :ancestor)
    end

    # A namespace's name as seen from a declaration's file. Core namespaces have no name, and
    # some paths cannot be spelled in a directive.
    def self.principal(file, identity)
      dir, namespace = identity
      return if namespace.empty?

      base = file.directory
      return namespace[Scope::NAME] if dir == base

      @relative ||= {}
      relative = @relative[[dir, base]] ||= Pathname.new(dir).relative_path_from(base).to_s
      name = "#{relative}/#{namespace}"
      name if name.match?(Scope::NAME)
    end

    def self.identity(file, name)
      [Pathname.new(file.directory).join(File.dirname(name)).cleanpath.to_s, File.basename(name)]
    end
    def ignores = directives.select { |d| d.name == "ignore" }

    def key
      case decl.kind
      when :constant then [decl.owner, decl.name].reject(&:empty?).join("::")
      when :cvar then "#{decl.owner}#{decl.name}"
      else "#{decl.owner}#{decl.level == :singleton ? '.' : '#'}#{decl.name}"
      end
    end

    def label
      kind = decl.kind.to_s
      kind = "singleton method" if decl.level == :singleton && decl.kind == :method
      kind = "class ivar" if decl.level == :singleton && decl.kind == :ivar
      "#{kind} #{key}"
    end

    def namespace = file.core? ? "(core)" : file.namespace

    # The namespace of a use as a message names it. One with the same name in another directory needs its path.
    def namespace_of(use)
      return "(core)" if use.file.core?
      return use.file.namespace unless use.file.namespace == file.namespace

      Subject.principal(file, use.file.identity) || use.file.namespace
    end

    def boundary_message(uses)
      where = uses.map { |use| namespace_of(use) }.uniq.sort.map(&:inspect)
      reason = if origin
                 owner, line = chain.find { |_, l| file.directives.fetch(l, []).include?(origin) }
                 "declared #{scope} by #{line ? '' : "the file's "}# declscope:#{scope}#{owner && " on #{owner}"}"
               elsif scope != Scope::PRIVATE
                 "#{scope} by default"
               else
                 "private to namespace #{namespace.inspect}"
               end
      "#{label} is #{reason}, but is used from namespace #{where.join(', ')} (needs #{needed})"
    end
  end
end
