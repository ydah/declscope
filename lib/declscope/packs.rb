# frozen_string_literal: true

require "rbconfig"
require "set"
require_relative "pack"

module Declscope
  # The packs one configuration enables, merged into lookups for the index.
  class Packs
    BUNDLED = %w[ruby activesupport rails rspec minitest].freeze
    BUNDLED.each { |name| require_relative "packs/#{name}" }

    attr_reader :packs, :warnings

    # Packs shipped by gems in the lockfile, under lib/declscope/packs/.
    def self.locked(root)
      @locked ||= {}
      versions = lockfile(root)
      @locked[[root, versions]] ||= versions.each_with_object({}) do |(gem, version), found|
        spec = Gem::Specification.find_by_name(gem, version)
        Dir[File.join(spec.full_gem_path, "lib/declscope/packs/*.rb")].each do |path|
          before = Pack.registry.keys
          load path
          (Pack.registry.keys - before).each { |name| found[name] = Pack.registry[name] }
        end
      rescue Gem::MissingSpecError
        next
      end
    end

    LIBRARY = RbConfig::CONFIG["rubylibdir"]
    # Bundler and RubyGems carry copies of gems such as Thor, and names such as Plugin.
    CARRIERS = %r{\A#{Regexp.escape(LIBRARY)}/(?:bundler|rubygems)/}

    # Locked gem versions by name.
    def self.lockfile(root) = locks(root).first

    # The directories of the locked gems by name, or nil for one that is not installed. An installed
    # copy of a gem that the project itself holds is no other code.
    def self.gems(root)
      versions, paths = locks(root)
      versions.each_with_object({}) do |(gem, version), found|
        next found[gem] = Gem::Specification.find_by_name(gem, version).full_gem_path unless (path = paths[gem])
        next if !path.match?(%r{\A(?:/|\.\.(?:/|\z))}) && (path.split("/") & Project::SKIPPED).empty?

        dir = File.expand_path(path, root)
        found[gem] = (dir if File.directory?(File.join(dir, "lib")))
      rescue Gem::MissingSpecError
        found[gem] = nil
      end
    end

    # The versions of the locked gems and where those with a path are, both by name.
    def self.locks(root)
      path = %w[Gemfile.lock gems.locked].map { |name| File.join(root, name) }.find { |p| File.file?(p) }
      return [{}, {}] unless path

      @lockfiles ||= {}
      @lockfiles[[path, File.mtime(path), File.size(path)]] ||= begin
        text = File.read(path).scrub
        spec = /^    ([^\s(]+) \(([^)\s-]+)(?:-[^)]*)?\)$/
        paths = text.scan(/^PATH\n  remote: (.+)\n((?:  .*\n)*)/).flat_map { |remote, specs| specs.scan(spec).map { |gem, _| [gem, remote] } }
        [text.scan(spec).to_h, paths.to_h]
      end
    end

    # The locked gems besides those in root, by name, if root holds a gem. They may extend it.
    def self.neighbors(root)
      own = Dir[File.join(root, "*.gemspec")].map { |path| File.basename(path, ".gemspec") }
      own.empty? ? {} : gems(root).except(*own).compact
    end

    # The Ruby files of the gems in the directories and of the standard library.
    def self.installed(directories)
      directories.flat_map { |dir| Dir[File.join(dir, "{lib,app}/**/*.rb")] } + Dir[File.join(LIBRARY, "**/*.rb")]
    end

    def self.for(config, root = nil)
      enable = config.dig("packs", "enable") || []
      disable = config.dig("packs", "disable") || []
      uses = %w[callbacks blocks].map { |key| config.dig("uses", key) || [] }
      @cache ||= {}
      # Without a root there is no lockfile. Otherwise a changed lockfile may bring other packs.
      @cache[[root, root && lockfile(root), enable, disable, uses]] ||= new(root, enable, disable, *uses)
    end

    def initialize(root, enable, disable, callbacks, blocks)
      external = root ? Packs.locked(root) : {}
      known = BUNDLED + external.keys
      (enable + disable).each do |name|
        raise ArgumentError, "packs: unknown pack #{name.inspect} (available: #{known.join(', ')})#{Declscope.suggest(name, known)}" unless known.include?(name)
      end
      @packs = (BUNDLED - disable + (external.keys & enable)).map { |name| Pack.registry.fetch(name) }
      @packs << custom(callbacks, blocks) unless callbacks.empty? && blocks.empty?
      @configured, @running = [callbacks, blocks].map { |names| names.to_set(&:to_sym) }
      versions = root ? Packs.lockfile(root) : {}
      @warnings = @packs.filter_map do |pack|
        locked = versions[pack.gem]
        next unless locked && !pack.requirement.satisfied_by?(Gem::Version.new(locked))

        "pack #{pack.name} expects #{pack.gem} #{pack.requirement}, but the lockfile has #{locked}"
      end
      @hooks = @packs.flat_map(&:hooks).to_set
      @rebinds = @packs.flat_map(&:rebinds).to_set
      @evaluators = @packs.flat_map(&:evaluators).to_set
      @reflections = @packs.map(&:reflections).reduce({}, :merge)
      @blocks = @packs.flat_map(&:blocks)
      @block_cache = {}
      @ancestry = @packs.map(&:ancestry).reduce({}, :merge)
      @macros = @packs.flat_map(&:macros)
      @macro_cache = {}
      @derivations = @packs.flat_map(&:derivations)
      @derived = {}
      @plain = {}
    end

    def hook?(name) = @hooks.include?(name)
    # Whether the configuration, not a pack, says that the macro takes names of methods.
    def configured?(name) = @configured.include?(name)
    # Whether the configuration says that its block and lambdas run on an instance.
    def runs?(name) = @running.include?(name)
    def rebind?(name) = @rebinds.include?(name)
    def evaluates?(name) = @evaluators.include?(name)
    def ancestry(name) = @ancestry.fetch(name, [])
    def reflection(name) = @reflections[name]

    # Whether no pack says anything about a call of the name, and the block neither. Most names are plain.
    def plain?(name)
      @plain.fetch(name) { @plain[name] = yield && !(rebind?(name) || evaluates?(name) || reflection(name) || derived(name).any?) }
    end

    # How self behaves inside the block passed to name, called on receiver (a constant path or nil).
    def block(name, receiver)
      named = @block_cache[name] ||= @blocks.select { |b| b.name === name }
      named.find { |b| b.receivers.nil? || b.receivers.include?(receiver) }&.self_is
    end

    # The methods of other names that a call of name reaches.
    def derived(name)
      @derived[name] ||= @derivations.flat_map do |pattern, to|
        name.match?(pattern) ? to.map { |template| name.to_s.sub(pattern, template) } : []
      end
    end

    def macro(name)
      @macro_cache.fetch(name) do
        @macro_cache[name] = @macros.find do |m|
          m.pattern.is_a?(Regexp) ? m.pattern.match?(name.to_s) : m.pattern == name
        end
      end
    end

    private

    def custom(callbacks, blocks)
      pack = Pack.new("callbacks", 1)
      blocks.each { |name| pack.block(name.to_sym, self_is: :instance) }
      callbacks.each { |name| pack.macro(name.to_sym, uses: { positional: true }) }
      pack
    end
  end
end
