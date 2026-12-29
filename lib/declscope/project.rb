# frozen_string_literal: true

require "pathname"
require "set"
require_relative "client"
require_relative "config"
require_relative "source"
require_relative "readers"
require_relative "scope"

module Declscope
  class Project
    RUBY_FILES = %w[.rb .rake .ru .gemspec .jbuilder .thor].freeze
    # Extensions, which name methods and variables of Ruby in strings, as in rb_iv_get(self, "@name").
    NATIVE = %w[.c .cc .cpp .cxx .h .hpp .java .rs].freeze
    # Files that may name any declaration but are not analyzed.
    TEMPLATES = [*%w[.erb .haml .slim .rhtml .tt .builder .rabl .arb .axlsx .prawn], *NATIVE].freeze
    # Directories that hold no code of the project.
    SKIPPED = %w[vendor node_modules tmp].freeze
    CONFIGS = %w[.declscope.yaml .declscope.yml].freeze
    BASELINES = %w[.declscope-baseline.yaml .declscope-baseline.yml].freeze
    private_constant :CONFIGS, :BASELINES

    # excluded: identifiers in each file the analysis leaves out, by path.
    # failures: messages by package left out, skipped: by file or directory left out.
    attr_reader :root, :sources, :paths, :excluded, :errors, :failures, :skipped, :packages

    def self.root = Client.root

    # The path as sources name it. root is a real path, which an absolute path may reach through a symbolic link.
    def self.relative(path, root, from = root)
      full, inside = File.expand_path(path, from), File.join(root, "")
      return full.delete_prefix(inside) if full.start_with?(inside)

      real = File.exist?(full) ? File.realpath(full) : File.join(File.realpath(File.dirname(full)), File.basename(full))
      real == root ? "." : real.delete_prefix(inside)
    rescue SystemCallError
      full
    end

    # allow_errors: what to leave out when a file has a syntax error: its :package or the :file.
    # :stale takes the file as it last was without one.
    # cache: a Hash that keeps files between projects of one long-lived process.
    # overlay: unsaved contents by project-relative path. A file in a directory of the project need not be on disk.
    def initialize(root: Project.root, config: nil, tests: true, allow_errors: false, cache: nil, overlay: {})
      @root = File.realpath(root)
      @cache, @overlay = cache || {}, overlay
      # Files by their nearest directory on disk, which is where the search for sources comes by.
      @unsaved = overlay.keys.group_by do |relative|
        dir = File.dirname(relative)
        dir = File.dirname(dir) until File.directory?(File.join(@root, dir))
        dir
      end
      @queue = []
      @pending = []
      @tests = tests
      @paths = []
      @sources = []
      @excluded = {}
      @errors = []
      @failures = {}
      @skipped = {}
      @packages = {}
      @allow_errors = allow_errors
      settings = Config.new
      if config
        @explicit = File.realpath(config)
        paths << @explicit
        settings = settings.load(@explicit)
      end
      @packs = {}.compare_by_identity
      visit(@root, ".", File.stat(@root), settings, nil)
      collect
      paths.uniq!
      unless failures.empty?
        sources.reject! do |file|
          next false unless failures.key?(file.directory)

          remember_names(file.path, file.content)
          true
        end
      end
      sources.sort_by!(&:path)
      settle_names
      subjects = subjects(sources.reject(&:test?))
      sources.each { |file| file.match_subject(subjects) if file.test? }
    end

    # Directories listed under internal that have no source, such as one with a wrong name.
    def empty_internal
      packages.values.flat_map { |config| config.settings["internal"] }.uniq.reject do |dir|
        sources.any? { |file| File.join(root, file.path).start_with?(File.join(dir, "")) }
      end
    end

    def filter_warnings = packages.values.flat_map(&:filters).uniq.flat_map { |filter| filter.warnings(paths - [@explicit]) }
    def excluded_names = excluded.each_value.reduce(Set.new) { |names, more| names.merge(more) }

    # The project after an edit of one analyzed file, without a look at the disk.
    # nil when the edit may change what other files are, which takes a new project.
    def edited(relative, content)
      return unless @allow_errors == :stale

      at = sources.bsearch_index { |file| file.path >= relative }
      return unless at && sources[at].path == relative

      job = @queue.find { |queued| queued.relative == relative }.dup
      job.content = content
      file = parsed([job]).first
      return unless file&.included? && file.replace(sources[at])
      return unless file.facts.compact.empty? && (!@compact || file.facts.modules == sources[at].facts.modules)

      dup.tap { |copy| copy.sources = [*sources[...at], file, *sources[at + 1..]] }
    end

    protected

    attr_writer :sources

    private

    Job = Struct.new(:relative, :content, :settings, :test, :config_paths, :packs)
    # A file as last seen: its settled stat and content on disk, the job and result of reading it,
    # the last result without a syntax error, the file's identifiers, whether it is a test by
    # the patterns, and the result with the names that settle_names gave.
    Entry = Struct.new(:stat, :disk, :job, :result, :valid, :scanned, :names, :patterns, :test, :settled)
    # A directory as last seen: its settled stat, the names in it that matter and a Child for each.
    # A large project has too many files to build their paths again for every edit.
    Listing = Struct.new(:stat, :names, :children)
    Child = Struct.new(:name, :path, :relative, :source, :template)

    def collect
      parsed(@queue).each_with_index do |file, i|
        if file&.included?
          sources << file
        else
          remember_names(@queue[i].relative, @queue[i].content)
        end
      end
      included = sources.to_set(&:path)
      @pending.each do |cancelled, only, jobs|
        next if jobs.any? { |job| included.include?(job.relative) }

        errors << [cancelled.first, 1, "filter.only stated in #{only.dir} matches " \
                 "#{cancelled.size} file(s) here, but an only above it removes them all, so this package is read as empty"]
      end
    end

    # Files by path, and by the path without the directory that a gem has in lib, if that is one file's:
    # test/cache_test.rb is about lib/active_support/cache.rb.
    def subjects(files)
      inner = files.group_by { |file| file.path[%r{(?:\A|.*/)lib/(?=[^/]+/)}]&.then { |lib| lib + file.path.delete_prefix(lib).partition("/").last } }
      inner = inner.select { |path, found| path && found.one? }.transform_values(&:first)
      inner.merge(files.to_h { |file| [file.path, file] })
    end

    # Read files with class A::B inside other modules again if that A belongs to one of them.
    def settle_names
      compact = sources.reject { |file| file.facts.compact.empty? }
      return unless (@compact = compact.any?)

      known = known_modules(compact)
      settled = compact.to_h do |file|
        entry = entry(file.path)
        naming = naming_in(file, known)
        fits = [file, entry.settled].compact.find { |known| known.facts.compact.all? { |nesting, raw, name| naming.call(nesting, raw) == name } }
        [file, fits || entry.settled = file.with_content(file.content, naming:)]
      end
      sources.map! { |file| settled.fetch(file, file) }
    end

    # The modules that any file defines, by themselves or as a part of another's name, whose own name
    # is the first of one in compact.
    def known_modules(compact)
      heads = compact.flat_map { |file| file.facts.compact.map { |_, raw, _| raw[/\A[^:]+/] } }.uniq
      pattern = /(?:\A|::)(?:#{Regexp.union(heads)})(?=::|\z)/
      sources.each_with_object(Set.new) do |file, names|
        guessed = file.facts.compact.map(&:last)
        file.facts.modules.each do |name, _|
          next if !name.match?(pattern) || guessed.any? { |guess| name == guess || name.start_with?("#{guess}::") }

          name.scan(pattern) { names << name[...Regexp.last_match.end(0)] }
        end
      end
    end

    # As Ruby does, look for A in the modules around the definition from the inside, then at the top level.
    # An autoloader makes Admin::Users of a directory admin/users.
    def naming_in(file, known)
      place = "/#{file.directory.delete("_").downcase}/"
      lambda do |nesting, raw|
        head = raw[/\A[^:]+/]
        around = nesting.find do |name|
          full = "#{name}::#{head}"
          known.include?(full) || place.include?("/#{full.gsub("::", "/").downcase}/")
        end
        around ||= nesting.first unless known.include?(head)
        around ? "#{around}::#{raw}" : raw
      end
    end

    # Sources in queue order, with nil for a file that cannot be read.
    def parsed(queue)
      stale = queue.reject do |job|
        entry = entry(job.relative)
        entry.job == job && (entry.result.is_a?(Error) || entry.result.current?)
      end
      arguments = stale.map { |job| [root, job.relative, job.content, job.settings, job.test, job.config_paths, job.packs] }
      stale.zip(arguments, Readers.read(arguments)) do |job, args, reading|
        entry = entry(job.relative)
        entry.job = job
        entry.settled = nil
        entry.result = reading.is_a?(Error) ? reading : entry.valid = Source.new(*args, reading:)
      end
      broken = []
      files = queue.map do |job|
        result = entry(job.relative).result
        next result unless result.is_a?(Error)
        # Generators keep ERB in templates named .rb. Like other templates, they only mention names.
        next if job.relative.match?(%r{(?:\A|/)templates?/}) && job.content.include?("<%")

        case @allow_errors
        when nil, false then broken << result.message
        when :stale then next entry(job.relative).valid
        when :package then failures[File.dirname(job.relative)] ||= result.message
        else skipped[job.relative] = result.message
        end
        nil
      end
      raise ParseError, broken.join("\n") if broken.any?

      files
    end

    def entry(relative) = @cache[relative] ||= Entry.new

    def read(relative, path, stat)
      entry = entry(relative)
      reread(entry, stat) do
        content = File.binread(path)
        entry.disk = content unless entry.disk == content
      end
      entry.disk
    end

    # Yields to read a file or directory again unless it is as it was the last time.
    def reread(record, stat)
      last = record.stat
      # This compares the times.
      return if last && (last <=> stat).zero? && last.size == stat.size && last.ino == stat.ino

      # Like git's racy check, trust a stat only if the file was older than timestamp granularity when read.
      settled = stat.mtime < Time.now - 2
      yield
      record.stat = (stat if settled)
    end

    # The directories, sources and configuration in dir. Adding or removing one changes
    # the time of dir, so other files need no look again.
    def listing(dir, within, stat)
      listing = @cache["#{dir}/"] ||= Listing.new
      reread(listing, stat) do
        listing.names = Dir.children(dir, encoding: Encoding::UTF_8).sort.select do |name|
          next true if source?(name) || name.start_with?(".declscope")
          next if skipped?(name, within)
          # A directory or perhaps a script.
          next true unless name.include?(".")

          File.directory?(path = File.join(dir, name)) && !File.symlink?(path)
        end
        listing.children = listing.names.map do |name|
          Child.new(name, File.join(dir, name), within == "." ? name : "#{within}/#{name}", source?(name), template?(name))
        end
      end
      listing
    end

    # Rails loads app/models/vendor as the project's own code.
    def skipped?(name, within)
      name.start_with?(".") || (SKIPPED.include?(name) && !(name == "vendor" && within.split("/").include?("app")))
    end

    def template?(name) = TEMPLATES.include?(File.extname(name))

    def source?(name)
      extension = File.extname(name)
      TEMPLATES.include?(extension) || RUBY_FILES.include?(extension) || %w[Gemfile Rakefile].include?(name)
    end

    # An executable such as bin/setup, which only its first line tells to be Ruby. Windows does not tell what is one.
    def script?(name, path, stat)
      !name.include?(".") && (stat.executable? || File::ALT_SEPARATOR) && stat.readable? && File.binread(path, 100).to_s.match?(/\A#!.*\bruby/n)
    end

    def discover(dir, names, candidates)
      name = candidates.find { |candidate| names.include?(candidate) && File.file?(File.join(dir, candidate)) }
      File.join(dir, name).tap { |file| paths << file } if name
    end

    def baseline_for(dir, names, configured, inherited)
      return discover(dir, names, BASELINES) || inherited unless configured

      paths << configured if File.file?(configured)
      configured
    end

    def test?(relative, patterns)
      entry = entry(relative)
      unless entry.patterns == patterns
        entry.patterns = patterns
        entry.test = patterns.any? { |glob| File.fnmatch?(glob, relative, File::FNM_PATHNAME | File::FNM_EXTGLOB) }
      end
      entry.test
    end

    # within: dir relative to the root.
    def visit(dir, within, stat, config, baseline)
      listing = listing(dir, within, stat)
      names = listing.names
      local = discover(dir, names, CONFIGS) unless @explicit
      config = config.load(local) if local
      settings = config.settings
      baseline = baseline_for(dir, names, settings["baseline"], baseline)
      settings = settings.merge("baseline" => baseline) if baseline

      cancelled = []
      jobs = []
      filters = config.filters
      nearest_only = filters.reverse.find(&:restricted?)
      packs = @packs[config] ||= Packs.for(settings, root)
      patterns = settings.dig("tests", "patterns")
      each_source_path(dir, within, listing, config, baseline) do |path, relative, template, stat|
        content = @overlay.fetch(relative) { read(relative, path, stat) }
        # No namespace or output can come from such a path.
        unless relative.valid_encoding?
          skipped[relative] = "#{relative.scrub("?")}: the path is not in UTF-8" unless template
          next remember_names(relative, content)
        end

        test = test?(relative, patterns)
        paths << path
        next remember_names(relative, content) if template || (test && !@tests)

        packages[within] ||= config
        next remember_names(relative, content) if filters.any? { |filter| filter.omitted?(path) }

        unless filters.all? { |filter| filter.admits?(path) }
          cancelled << relative if nearest_only&.admits?(path)
          remember_names(relative, content)
          next
        end

        jobs << Job.new(relative, content, settings, test, config.paths, packs)
      end
      @queue.concat(jobs)
      @pending << [cancelled, nearest_only, jobs] unless cancelled.empty?
    end

    def each_source_path(dir, within, listing, config, baseline)
      listing.children.each do |child|
        name, path, relative = child.name, child.path, child.relative
        stat = File.lstat(path)
        if stat.directory?
          next if skipped?(name, within)
          # Such as the data of a database in a container, which belongs to another user.
          next skipped[relative] = "#{relative}: no permission to read the directory" unless stat.readable? && stat.executable?

          visit(path, relative, stat, config, baseline)
        elsif stat.file? && (child.source || script?(name, path, stat))
          next skipped[relative] = "#{relative}: no permission to read the file" unless stat.readable? || @overlay.key?(relative)

          yield path, relative, child.template, stat
        end
      rescue Errno::ENOENT, Errno::ENOTDIR
        # An editor or git removed it after the listing.
        raise if File.exist?(path)
      end
      @unsaved.fetch(within, []).each do |relative|
        name = File.basename(relative)
        path = File.join(@root, relative)
        inner = path.delete_prefix(File.join(dir, "")).scrub("?").split("/")[..-2]
        next if (inner.empty? && listing.names.include?(name)) || !source?(name) || inner.each_index.any? { |i| skipped?(inner[i], File.join(within, *inner[...i])) }

        yield path, relative, template?(name), nil
      end
    end

    def remember_names(relative, content)
      entry = entry(relative)
      unless entry.scanned.equal?(content)
        entry.scanned = content
        pattern = /@{0,2}[a-zA-Z_\x80-\xff][\w\x80-\xff]*[!?=]?/n
        pattern = /(?<=")#{pattern}(?=")/n if NATIVE.include?(File.extname(relative))
        entry.names = content.b.scan(pattern).each_with_object(Set.new) do |name, names|
          name.force_encoding(Encoding::UTF_8)
          names << -name
          names << -name.chop if name.end_with?("=")
        end
      end
      excluded[relative] = entry.names
    end
  end
end
