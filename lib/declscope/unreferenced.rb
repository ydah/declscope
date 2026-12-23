# frozen_string_literal: true

require "rbconfig"
require "set"
require_relative "packs"

module Declscope
  # Finds private methods and constants that nothing refers to. What syntax cannot resolve, such as a
  # name in a string or a gem that calls a method it expects, counts as a reference.
  class Unreferenced
    WORD = /(?<![\w@$])[a-zA-Z_]\w*[!?=]?/
    MODULE = /^\s*(?:class|module)\s+(?:\w+::)*(\w+)/
    # Parts of names built with interpolation or concatenation, such as "visit_#{type}".
    PREFIX = /([a-zA-Z_]\w+_)(?:\#\{|["'])/
    SUFFIX = /(?:\}|["'])(_\w+[!?=]?)/

    # Declarations left out because they may override methods of gems that cannot be read.
    attr_reader :unknown

    def initialize(analysis)
      @index = analysis.index
      @root = analysis.project.root
      @unknown = []
      found = unmentioned(analysis.sites.select { |site| candidate?(site.decl) }, analysis.sources)
      @sites = unexpected(found).to_set.compare_by_identity
    end

    def include?(site) = @sites.include?(site)

    private

    def candidate?(decl)
      %i[method constant].include?(decl.kind) && decl.visibility == :private && decl.name.match?(/\A\w+[!?=]?\z/) &&
        @index.uses(decl).all? { |use| inside?(decl, use) } && !@index.uncertain?(decl) && !@index.overrides?(decl)
    end

    # A recursive call does not keep a method alive.
    def inside?(decl, use)
      decl.kind == :method && use.file.equal?(decl.file) &&
        use.location.start_offset.between?(decl.start.start_offset, decl.start.end_offset)
    end

    # Leave out names that the text of the project has more often than the index can account for.
    def unmentioned(sites, sources)
      names = sites.to_set { |site| site.decl.name }
      counts, prefixes, suffixes = Hash.new(0), Set.new, Set.new
      sources.each do |file|
        text = file.content
        text.scan(WORD) { |word| counts[word] += 1 if names.include?(word) || names.include?(word = word.delete_suffix("=")) }
        text.scan(PREFIX) { |(prefix)| prefixes << prefix }
        text.scan(SUFFIX) { |(suffix)| suffixes << suffix }
      end
      built = /\A#{Regexp.union(prefixes.to_a)}|#{Regexp.union(suffixes.to_a)}\z/
      sites.reject { |site| site.decl.name.match?(built) || counts[site.decl.name] > @index.mentions(site.decl.name).size }
    end

    # Leave out names that a gem or the standard library has, if the declaring module may meet its code.
    def unexpected(sites)
      return sites if sites.empty?

      names = sites.to_set { |site| site.decl.name }
      gems = Packs.lockfile(@root)
      directories = gems.filter_map do |gem, version|
        Gem::Specification.find_by_name(gem, version).full_gem_path
      rescue Gem::MissingSpecError
        nil
      end
      files = directories.flat_map { |dir| Dir[File.join(dir, "{lib,app}/**/*.rb")] }
      files.concat(Dir[File.join(RbConfig::CONFIG["rubylibdir"], "**/*.rb")])
      modules = Set.new
      files.each do |path|
        text = File.binread(path)
        text.scan(WORD) { |word| names.delete(word) || names.delete(word.delete_suffix("=")) }
        text.scan(MODULE) { |(name)| modules << name }
      end
      left = sites.select { |site| names.include?(site.decl.name) || !(open?(site.decl) || modules.include?(site.decl.owner[/\w+\z/])) }
      return left if gems.any? && directories.size == gems.size

      @unknown, known = left.partition { |site| open?(site.decl) }
      known
    end

    # Whether the module inherits from, or is mixed into, something outside the project.
    def open?(decl) = @index.unknown_ancestor?(decl) || @index.unknown_host?(decl)
  end
end
