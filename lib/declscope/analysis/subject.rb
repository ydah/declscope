# frozen_string_literal: true

module Declscope
  class Subject
    DEFAULTS = { method: "private_methods", constant: "private_constants",
                 ivar: "instance_variables", cvar: "instance_variables" }.freeze
    SCOPES = Scope::ALL.to_h { |scope| [scope.to_s, scope] }.freeze
    attr_reader :decl, :uses, :chain, :directives, :scope, :default, :needed, :outside
    attr_accessor :qualify

    def initialize(decl, uses)
      @decl = decl
      @uses = uses
      @chain = [[nil, decl.start.start_line], *decl.parents, [nil, nil]]
      @directives = chain.flat_map { |_, line| file.directives.fetch(line, []) }
      @default = if decl.visibility == :private
                   SCOPES.fetch(file.config.fetch("defaults").fetch(DEFAULTS.fetch(decl.kind)))
                 else
                   Scope::SHARED
                 end
      @scope = origin ? SCOPES.fetch(origin.name) : default
      @outside = uses.reject { |use| use.file.identity == file.identity }
      @needed = Scope.narrowest(outside.map { |use| { from_test: use.file.test?, same_namespace: false } })
    end

    def file = decl.file
    def rules = file.config["rules"]
    def scopes = @scopes ||= directives.select { |d| SCOPES.key?(d.name) }
    def origin = scopes.first
    def fallback = scopes[1] ? SCOPES.fetch(scopes[1].name) : default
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

    def boundary_message(uses)
      where = uses.map { |use| use.file.core? ? "(core)" : use.file.namespace }.uniq.sort.map(&:inspect)
      reason = if origin
                 owner, line = chain.find { |_, l| file.directives.fetch(l, []).include?(origin) }
                 "declared #{scope} by #{line ? '' : "the file's "}# declscope:#{scope}#{owner && " on #{owner}"}"
               else
                 "#{scope} to namespace #{namespace.inspect}"
               end
      "#{label} is #{reason}, but is used from namespace #{where.join(', ')}"
    end
  end
end
