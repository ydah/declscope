# frozen_string_literal: true

require "set"
require_relative "packs"
require_relative "readers"
require_relative "rule"

module Declscope
  # Finds private methods and constants that nothing refers to, or only others of them, and variables
  # that are only assigned. What syntax cannot resolve, such as a
  # name in a string or a gem that calls a method it expects, counts as a reference.
  class Unreferenced
    # The words of source text: how often each of the given names occurs, and parts of names built
    # with interpolation or concatenation, such as "visit_#{type}". Names and text are bytes.
    class Words
      WORD = /(?<![\w@$\x80-\xff])@{0,2}[a-zA-Z_\x80-\xff][\w\x80-\xff]*[!?=]?/n
      # A search for _ is faster than one for a word that ends with it.
      PREFIX_END = /_(?:\#\{|["'])/
      SUFFIX = /(?:\}|["'])(_[\w\x80-\xff]+[!?=]?)/n
      # A keyword may name an attribute to assign, as in with(name: 1).
      LABEL = /(?<![\w:@$\x80-\xff])([a-z_\x80-\xff][\w\x80-\xff]*):(?!:)/n

      attr_reader :counts, :prefixes, :suffixes

      def initialize(names)
        @names = names
        @words = names.map { |name| name.delete_suffix("=") }
        @writers = names.filter_map { |name| name.delete_suffix("=") if name.end_with?("=") }
        clear
      end

      # A copy looks for the same names in other text.
      def initialize_copy(_) = clear

      # parts: also look for the parts of names, which do not depend on the names.
      def read(text, parts: true)
        text = text.b
        # Looking for each name costs more than reading every word if there are many.
        if @words.size > 80 || @words.any? { |word| text.include?(word) }
          words = text.scan(WORD).tally
          words.each do |word, count|
            word = word.delete_suffix("=") if word.end_with?("=") && !@names.include?(word)
            @counts[word] += count if @names.include?(word)
          end
          if @writers.any? { |name| words.key?(name) }
            text.scan(LABEL) { |(label)| @counts["#{label}="] = Float::INFINITY if @names.include?("#{label}=") }
          end
        end
        return unless parts

        text.scan(PREFIX_END) do
          finish = $~.begin(0)
          start = (text.rindex(/[^\w\x80-\xff]/n, finish) || -1) + 1
          prefix = text[start..finish].sub(/\A\d+/, "")
          @prefixes << prefix if prefix.size > 2
        end
        text.scan(SUFFIX) { |(suffix)| @suffixes << suffix }
      end

      def add(other)
        other.counts.each { |word, count| @counts[word] += count }
        @prefixes.merge(other.prefixes)
        @suffixes.merge(other.suffixes)
      end

      def count(name) = @counts.fetch(name, 0)
      def built?(name) = name.delete("@").match?(@built ||= /\A#{Regexp.union(@prefixes.to_a)}|#{Regexp.union(@suffixes.to_a)}\z/)

      private

      def clear = (@counts, @prefixes, @suffixes = Hash.new(0), Set.new, Set.new)
    end

    # Where the bake command finds its tasks, which are methods at the top level.
    TASKS = %r{(?:\A|/)bake(?:/|\.rb\z)}
    # A person calls the methods that such a script defines.
    CONSOLE = /\b(?:IRB|Pry)\.start\b/n
    # Ruby calls these on an object even if they are private: conversions, operators, and what it shows of an object or error.
    IMPLICIT = %w[
      to_a to_ary to_c to_f to_hash to_i to_int to_io to_open to_path to_proc to_r to_regexp to_s to_str coerce each hash
      begin end inspect instance_variables_to_inspect exception message detailed_message backtrace set_backtrace
    ].freeze
    # What such a macro names, it reads from a variable that another class may set.
    READER = /attr_(?:reader|accessor)\b((?:[^\n]*,[ \t]*\n)*[^\n]*)/n
    MODULE = /(?:class|module)[ \t]+([\w:]+)/

    # The words of the sources. Those of each file are kept for the next analysis, which reads only
    # changed files again, and the others for names that are new.
    def self.mentioned(sources, names)
      old, known = @mentioned
      old, known = Set.new, {} unless old&.intersect?(names)
      all, further = Words.new(old | names), Words.new(names - old)
      more = !old.superset?(names)
      stale = sources.reject { |file| known.key?(file) }
      fresh = Readers.share(stale, Readers.count(stale.sum { |file| file.content.bytesize })) do |files|
        files.map { |file| all.dup.tap { |words| words.read(file.content) } }
      end
      fresh = stale.zip(fresh.flatten(1)).to_h.compare_by_identity
      read = sources.each_with_object({}.compare_by_identity) do |file, words|
        words[file] = fresh[file] || known[file]
        further.read(file.content, parts: false) if more && !fresh.key?(file)
        next if further.counts.empty?

        words[file] = all.dup.tap { |sum| [known[file], further].each { |part| sum.add(part) } }
        further = further.dup
      end
      @mentioned = [old | names, read]
      read.each_value.with_object(Words.new(names)) { |own, words| words.add(own) }
    end

    # The words and modules of gems and the standard library. The last answer is kept, because
    # installed code stays the same while the project is edited, and reads on for names that are new.
    # The block returns the names that count, given the modules if they are known.
    def self.installed(directories)
      @installed = nil unless @installed&.first == directories
      names = yield @installed&.last
      _, paths, known, words, modules = @installed || [directories, Packs.installed(directories), Set.new, Words.new(names), Set.new]
      return [words, modules] if @installed && known.superset?(names)

      Readers.share(paths) { |some| survey(some, names - known, @installed.nil?) }.each do |more, others|
        words.add(more)
        modules.merge(others)
      end
      @installed = [directories, paths, known | names, words, modules]
      [words, modules]
    end

    # whole: also what does not depend on the names.
    def self.survey(paths, names, whole)
      paths.each_with_object([Words.new(names), Set.new]) do |path, (words, modules)|
        text = File.binread(path)
        words.read(text, parts: whole)
        text.scan(READER) { |(list)| list.scan(/[\w\x80-\xff]+/n) { |name| words.counts["@#{name}"] += 1 if names.include?("@#{name}") } }
        next if !whole || path.match?(Packs::CARRIERS)

        # The indentation tells what a module is in. Each is known by the ends of its full name.
        around = []
        text.scan(MODULE) do |(name)|
          keyword = $~.begin(0)
          line = (text.rindex("\n", keyword) || -1) + 1
          next unless text[line...keyword].strip.empty?

          around.pop while around.any? && around.last.first >= keyword - line
          around << [keyword - line, *name.split("::").reject(&:empty?)]
          path = around.flat_map { |_, *names| names }
          path.each_index { |at| modules << path[at..].join("::") }
        end
      end
    end
    private_class_method :survey

    # unknown: declarations left out because gems that cannot be read may use them.
    attr_reader :sites, :unknown

    def initialize(analysis)
      @index = analysis.index
      @root = analysis.project.root
      # Whoever uses a gem may call what it defines at the top level.
      @published = analysis.project.paths.filter_map { |path| File.join(File.dirname(path), "lib", "") if path.end_with?(".gemspec") }
      @ran = (analysis.evidence&.calls || []).group_by(&:first)
      # Most have a use, which takes less time to see than the rest.
      found = closed(analysis.sites.select { |site| site.decl.visibility == :private })
      found = unmentioned(closed(found.select { |site| candidate?(site.decl) && !ran?(site.decl) }), analysis.sources)
      @sites = closed(unexpected(found)).to_set.compare_by_identity
    end

    def include?(site) = @sites.include?(site)

    private

    def candidate?(decl)
      decl.name.match?(/\A@{0,2}[\w[^\x00-\x7F]]+[!?=]?\z/) &&
        !(decl.owner == "Object" && (decl.file.path.match?(TASKS) || File.join(@root, decl.file.path).start_with?(*@published) || decl.file.content.b.match?(CONSOLE))) &&
        !IMPLICIT.include?(decl.name) && !@index.uncertain?(decl) && !@index.overrides?(decl) && !@index.shares?(decl) && !@index.unknown_host?(decl) && !calls_super?(decl) && !kept?(decl) && !documented?(decl) &&
        !(decl.kind == :ivar && @index.adrift?(decl.name))
    end

    # Whether the assignment that declares a variable also reads it, as in @users ||= load, or a macro
    # that takes its name may, here or in a related module, as in pattr_initialize :users.
    def kept?(decl)
      return false unless %i[ivar cvar].include?(decl.kind)
      return true if decl.file.content.b.match?(/(?<!:):#{decl.name.delete("@").b}(?![\w\x80-\xff])/n) || @index.tied?(decl)

      decl.file.facts.references.any? do |ref|
        ref.name == decl.name && ref.via != :write && ref.kind == decl.kind && ref.owner == decl.owner &&
          ref.positions.each_slice(4).any? { |offset, *| offset == decl.location.start_offset }
      end
    end

    # Whether RDoc is told to show it though it is private, as a class of other code may use it.
    def documented?(decl)
      start, content = decl.location.start_offset, decl.file.content
      content.byteslice(start...content.byteindex("\n", start)).match?(/#.*:doc:/)
    end

    # Whether a trace has a call from inside the method.
    def ran?(decl)
      decl.kind == :method && @ran[decl.file.path]&.any? { |_, line| line.between?(decl.start.start_line, decl.start.end_line) }
    end

    # Leave out what other code uses, until the declarations that are left are used by each other at most.
    def closed(sites)
      bodies = sites.select { |site| body?(site) }.group_by { |site| site.file.path }
      left = sites.select do |site|
        site.idle? || site.uses.all? { |use| use.via == :write || bodies[use.file.path]&.any? { |body| body.holds?(use) } }
      end
      left.size == sites.size ? left : closed(left)
    end

    # Whether the uses in it go away with it. Those in a private class are not worth a finding of their
    # own, and someone knows a use of what an ignore keeps.
    def body?(site)
      (site.decl.kind == :method || (site.decl.kind == :constant && !@index.module?(site.key))) &&
        site.ignores.none? { |directive| directive.rules.include?(Rule::UNREFERENCED) }
    end

    # A method that calls super overrides something, even if the project does not show what.
    def calls_super?(decl)
      decl.file.facts.references.any? do |ref|
        ref.via == :super && ref.name == decl.name && ref.owner == decl.owner && ref.level == decl.level
      end
    end

    # Leave out names that the text of the project has more often than the index can account for.
    def unmentioned(sites, sources)
      words = Unreferenced.mentioned(sources, sites.to_set { |site| site.decl.name.b })
      sites.reject do |site|
        name = site.decl.name
        words.built?(name.b) || words.count(name.b) > @index.mentions(name).size + @index.calls_on_objects(name)
      end
    end

    # Leave out names that a gem or the standard library has, if the declaring module may meet its code.
    def unexpected(sites)
      return sites if sites.empty?

      gems = Packs.gems(@root)
      directories = gems.values.compact
      missing = gems.filter_map { |gem, dir| gem.delete("-_").downcase unless dir }
      exposed = lambda do |modules|
        sites.select { |site| modules.nil? || @index.unknown_ancestors(site.decl).any? || reopens?(site.decl, modules) }
      end
      words, modules = Unreferenced.installed(directories) { |known| exposed.call(known).to_set { |site| site.decl.name.b } }
      left = sites - exposed.call(modules).select { |site| words.count(site.decl.name.b).positive? || words.built?(site.decl.name.b) }
      readable = missing.empty? && directories.any?
      @unknown, known = left.partition do |site|
        missing.include?(site.decl.owner[/\A[^:]+/].downcase) ||
          @index.unknown_ancestors(site.decl).any? { |path| path ? !read?(path, modules) : !readable }
      end
      known
    end

    # Whether the module is among those of the gems and the standard library, or part of Ruby.
    def read?(path, modules) = modules.include?(path = path.delete_prefix("::")) || Object.const_defined?(path)

    # Whether the declaring module or an ancestor may also be defined outside the project.
    def reopens?(decl, modules)
      @index.chain(decl.owner, decl.level).any? { |owner, _| modules.include?(owner[/\w+\z/]) }
    end
  end
end
