# frozen_string_literal: true

require "pathname"
require "set"
require_relative "config"
require_relative "source"
require_relative "scope"

module Declscope
  class Project
    RUBY_FILES = %w[.rb .rake .ru .gemspec .jbuilder].freeze
    TEMPLATES = %w[.erb .haml .slim .rhtml].freeze

    attr_reader :root, :sources, :paths, :excluded_names, :errors, :failures, :packages

    def self.root
      Pathname.pwd.ascend do |dir|
        return dir.to_s if dir.join("Gemfile").file? || dir.join("gems.rb").file?
      end
      Dir.pwd
    end

    # cache: a Hash that keeps parsed files between projects of one long-lived process.
    # overlay: unsaved contents by project-relative path.
    def initialize(root: Project.root, config: nil, tests: true, allow_errors: false, cache: nil, overlay: {})
      @root = File.realpath(root)
      @cache, @overlay = cache, overlay
      @queue = []
      @pending = []
      @tests = tests
      @paths = []
      @sources = []
      @excluded_names = Set.new
      @errors = []
      @failures = {}
      @packages = {}
      @allow_errors = allow_errors
      settings = Config.new
      if config
        @explicit = File.realpath(config)
        paths << @explicit
        settings = settings.load(@explicit)
      end
      visit(@root, settings, nil)
      collect
      paths.uniq!
      sources.reject! do |file|
        next false unless failures.key?(File.dirname(file.path))

        remember_names(file.content)
        true
      end
      sources.sort_by!(&:path)
      subjects = sources.reject(&:test?).to_h { |file| [file.path, file] }
      sources.each { |file| file.match_subject(subjects) if file.test? }
    end

    private

    Job = Data.define(:relative, :content, :settings, :test, :config_paths)

    def collect
      parsed(@queue).each_with_index do |file, i|
        if file.is_a?(Source) && file.included?
          sources << file
        else
          remember_names(@queue[i].content)
        end
      end
      included = sources.to_set(&:path)
      @pending.each do |cancelled, only, jobs|
        next if jobs.any? { |job| included.include?(job.relative) }

        errors << [cancelled.first, 1, "filter.only stated in #{only.dir} matches " \
                 "#{cancelled.size} file(s) here, but an only above it removes them all, so this package is read as empty"]
      end
    end

    # Sources or errors in queue order.
    def parsed(queue)
      queue.map do |job|
        hit = @cache&.[](job.relative)
        hit = nil unless hit&.first == job
        result = hit ? hit[1] : build(job)
        if @cache && result.is_a?(Source)
          @cache[job.relative] = [job, result, @stats&.delete(job.relative) || hit&.[](2)]
        end
        next result unless result.is_a?(Error)
        raise result unless @allow_errors

        failures[File.dirname(job.relative)] ||= result.message
        nil
      end
    end

    # With a cache, an unchanged stat reuses the cached content instead of reading the file.
    def read(relative, path)
      return File.binread(path) unless @cache

      stat = File.stat(path)
      key = [stat.mtime, stat.size, stat.ino]
      hit = @cache[relative]
      # Like git's racy check, trust the stat only once the file is older than timestamp granularity.
      return hit.first.content if hit && hit[2] == key && stat.mtime < Time.now - 2

      @stats ||= {}
      @stats[relative] = key
      File.binread(path)
    end

    def build(job)
      Source.new(root, job.relative, job.content, job.settings, job.test, job.config_paths)
    rescue Error => e
      e
    end

    def discover(dir, stem)
      %w[yaml yml].each do |extension|
        file = File.join(dir, "#{stem}.#{extension}")
        next unless File.file?(file)

        paths << file
        return file
      end
      nil
    end

    def baseline_for(dir, configured, inherited)
      return discover(dir, ".declscope-baseline") || inherited unless configured

      paths << configured if File.file?(configured)
      configured
    end

    def visit(dir, config, baseline)
      local = discover(dir, ".declscope") unless @explicit
      config = config.load(local) if local
      settings = config.settings
      baseline = baseline_for(dir, settings["baseline"], baseline)
      settings = settings.merge("baseline" => baseline) if baseline

      cancelled = []
      jobs = []
      filters = config.filters
      nearest_only = filters.reverse_each.find(&:restricted?)
      each_source_path(dir, config, baseline) do |path, template|
        relative = path.delete_prefix(File.join(root, ""))
        test = settings.dig("tests", "patterns").any? { |glob| File.fnmatch?(glob, relative, File::FNM_PATHNAME) }
        paths << path
        content = @overlay.fetch(relative) { read(relative, path) }
        next remember_names(content) if template || (test && !@tests)

        packages[File.dirname(relative)] = config
        next remember_names(content) if filters.any? { |filter| filter.omitted?(path) }

        unless filters.all? { |filter| filter.admits?(path) }
          cancelled << relative if nearest_only&.admits?(path)
          remember_names(content)
          next
        end

        jobs << Job.new(relative, content, settings, test, config.paths)
      end
      @queue.concat(jobs)
      @pending << [cancelled, nearest_only, jobs] unless cancelled.empty?
    end

    def each_source_path(dir, config, baseline)
      Dir.children(dir, encoding: Encoding::UTF_8).sort.each do |entry|
        path = File.join(dir, entry)
        next if File.symlink?(path)
        if File.directory?(path)
          visit(path, config, baseline) unless entry.start_with?(".") || %w[vendor node_modules tmp].include?(entry)
          next
        end
        next unless File.file?(path)

        extension = File.extname(entry)
        template = TEMPLATES.include?(extension)
        next unless template || RUBY_FILES.include?(extension) || %w[Gemfile Rakefile].include?(entry)

        yield path, template
      end
    end

    def remember_names(content)
      content.scan(/@{0,2}[a-zA-Z_][a-zA-Z_0-9]*[!?=]?/) do |name|
        excluded_names << name
        excluded_names << name.chop if name.end_with?("=")
      end
    end
  end
end
