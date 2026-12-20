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

    def initialize(root: Project.root, config: nil, tests: true, allow_errors: false)
      @root = File.realpath(root)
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
      accepted = false
      filters = config.filters
      nearest_only = filters.reverse_each.find(&:restricted?)
      each_source_path(dir, config, baseline) do |path, template|
        relative = path.delete_prefix(File.join(root, ""))
        test = settings.dig("tests", "patterns").any? { |glob| File.fnmatch?(glob, relative, File::FNM_PATHNAME) }
        paths << path
        content = File.binread(path)
        next remember_names(content) if template || (test && !@tests)

        packages[File.dirname(relative)] = config
        next remember_names(content) if filters.any? { |filter| filter.omitted?(path) }

        unless filters.all? { |filter| filter.admits?(path) }
          cancelled << relative if nearest_only&.admits?(path)
          remember_names(content)
          next
        end

        file = parse(relative, content, settings, test, config.paths)
        if file&.included?
          accepted = true
          sources << file
        else
          remember_names(content)
        end
      end
      return if cancelled.empty? || accepted

      errors << [cancelled.first, 1, "filter.only stated in #{nearest_only.dir} matches " \
               "#{cancelled.size} file(s) here, but an only above it removes them all, so this package is read as empty"]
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

    def parse(relative, content, settings, test, config_paths)
      Source.new(root, relative, content, settings, test, config_paths)
    rescue Error => e
      raise unless @allow_errors

      failures[File.dirname(relative)] ||= e.message
      nil
    end

    def remember_names(content)
      content.scan(/@{0,2}[a-zA-Z_][a-zA-Z_0-9]*[!?=]?/) do |name|
        excluded_names << name
        excluded_names << name.chop if name.end_with?("=")
      end
    end
  end
end
