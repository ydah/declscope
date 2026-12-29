# frozen_string_literal: true

require "prism"
require_relative "directive"
require_relative "namespace"
require_relative "index"

module Declscope
  class Source
    LIBRARY = %r{(?:\A|/)(?:lib|app|config)/}
    TESTS = %r{(?:\A|/)(?:tests?|spec)/}
    # What generators such as Racc and protoc write at the top of a file.
    GENERATED = /DO NOT (?:EDIT|MODIFY)|auto(?:matically |-)generated/i
    private_constant :LIBRARY, :TESTS, :GENERATED
    # What an absolute path starts with, on Windows a drive.
    ROOT = %r{\A(?:[A-Za-z]:)?/}
    # The byte order mark that some editors put at the start of a file.
    BOM = "\xEF\xBB\xBF".b.freeze
    # What reading one file yields. It holds plain data, so a worker process can send it back.
    # directories: whether each directory that a directive names was there.
    Reading = Struct.new(:generated, :encoding, :identity, :errors, :bindings, :directives, :named, :empty, :facts, :directories)

    # Most files have no directive, so they share these.
    NO_DIRECTIVES = Hash.new([].freeze).freeze
    NO_BINDINGS = {}.freeze
    private_constant :NO_DIRECTIVES, :NO_BINDINGS

    # Later Rubies reject some code that a released one runs.
    def self.parse(content, **)
      latest = Prism.parse(content, version: "latest", **)
      return latest if latest.success?

      %w[3.3.0 4.0.0].lazy.map { |version| Prism.parse(content, version:, **) }.find(&:success?) || latest
    end

    attr_reader :root, :config_paths, :path, :config, :content, :result, :identity, :packs

    # reading: the outcome of Source.read for the same arguments, if another process already has it.
    # naming: see Index::Facts#compact_name.
    def initialize(root, path, content, config, test, config_paths, packs = Packs.for(config, root), reading: nil, naming: nil)
      @config_paths, @packs = config_paths, packs
      @root, @path, @config, @test = root, path, config, test
      @content = content
      @reading = reading || read(naming)
      # The tree served to read the file. Dropping it keeps sources small.
      @result = nil
      @content = content.dup.force_encoding(@reading.encoding) unless content.encoding == @reading.encoding
      @identity = @reading.identity
    end

    def self.read(...) = new(...).reading

    attr_reader :reading

    def errors = reading.errors
    def bindings = reading.bindings
    def directives = reading.directives
    def facts = reading.facts

    def test? = @test
    def empty? = reading.empty
    def included? = !reading.generated
    def namespace = identity.last
    def directory = @directory ||= File.dirname(path)
    def core? = namespace.empty?

    # Whether code in another file can run together with the top level of this one. Rakefiles, tests
    # and scripts load the library, which does not load them.
    def serves?(other)
      return path == other.path if script?
      return other.rake? if rake?
      return other.testing? if testing?

      path.match?(LIBRARY) || !path.include?("/") || other.path.start_with?(path[%r{\A[^/]+/}])
    end

    # Whether it is a test or stands beside them, as a helper does.
    def testing? = test? || path.match?(TESTS)
    # An executable without an extension, which is a program of its own.
    def script? = @script.nil? ? @script = !File.basename(path).match?(/\.|\A(?:Gem|Rake)file\z/) : @script
    def rake? = path.end_with?(".rake") || File.basename(path) == "Rakefile"

    # The name and level of the one method around every use of an instance variable, unless it calls super.
    def only_method(variable)
      uses = facts.references.select { |ref| ref.name == variable }
      return if uses.empty? || facts.possible.include?(variable)

      offsets = uses.flat_map { |ref| ref.positions.each_slice(4).map(&:first) }
      @methods ||= facts.members.each_value.flat_map do |events|
        events.filter_map { |event, decl| decl if event == :declare && decl.kind == :method }
      end
      method = @methods.find { |decl| decl.start.cover?(offsets[0]) }
      return unless method && offsets.all? { |offset| method.start.cover?(offset) }
      return unless @methods.one? { |decl| offsets.any? { |offset| decl.start.cover?(offset) } }

      [method.name, method.level] if facts.references.none? do |ref|
        ref.via == :super && ref.name == method.name && ref.level == method.level
      end
    end

    def with_content(text, naming: facts.naming)
      copy = Source.new(root, path, text, config, test?, config_paths, packs, naming:)
      copy.subject = @subject if @subject
      copy
    end

    def match_subject(subjects)
      @identity = reading.identity
      self.subject = subjects[subject_paths.find { |path| subjects.key?(path) }]
    end

    # Take the place of an earlier reading of this file. False if its namespace is another,
    # because tests may share it.
    def replace(earlier)
      return true if equal?(earlier)
      return false unless [reading.identity, reading.named] == [earlier.reading.identity, earlier.reading.named]

      @identity = reading.identity
      self.subject = earlier.subject
      true
    end

    # The file's own directory may be one that an editor has yet to create.
    def directory?(relative)
      return true if relative == "."

      path = File.expand_path(relative, File.join(@root, directory))
      (@directories ||= {})[path] = File.directory?(path)
    end

    # Whether reading the same content again would yield the same.
    def current? = reading.directories.nil? || reading.directories.all? { |path, found| File.directory?(path) == found }

    protected

    attr_reader :subject

    def subject=(file)
      @subject = file
      @identity = file.identity if file && !reading.named
    end

    private

    # Where the code that a test is about may be, best first.
    def subject_paths
      @subject_paths ||= begin
        dirs = config.dig("tests", "roots").flat_map do |from, targets|
          # The directory of tests may be inside that of an engine or a gem, such as core/spec.
          before, found, after = "/#{directory}/".partition("/#{from}/")
          next [] if found.empty?

          targets.map { |target| File.expand_path(File.join("/", before, target, after)).sub(ROOT, "") }
        end
        # A name such as pr-upload differs from its namespace.
        names = [Namespace.stem(path, true), reading.identity.last].uniq
        [*dirs, directory].product(names).map { |dir, name| File.join(dir, "#{name}.rb").sub(%r{\A\.?/}, "") }
      end
    end

    def read(naming)
      @result = Source.parse(content, filepath: path)
      @content = result.source.source
      encoding = @content.encoding
      first = result.value.statements.body.first&.start_line || Float::INFINITY
      generated = result.comments.any? do |comment|
        comment.location.start_line < first && comment.location.slice.match?(GENERATED)
      end
      return Reading.new(generated: true, encoding:) if generated

      if (error = result.errors.first)
        raise Error, "#{path}:#{error.location.start_line}:#{error.location.start_column + 1}: #{error.message}"
      end
      binder = Directive::Binder.new(self, first)
      identity = binder.identity || [directory, Namespace.from_path(path, test?)]
      bindings = binder.bindings.empty? ? NO_BINDINGS : binder.bindings
      directives = binder.directives.empty? ? NO_DIRECTIVES : binder.directives
      Reading.new(false, encoding, identity, binder.errors, bindings, directives,
                  !binder.identity.nil?, result.value.statements.body.empty?, Index::Facts.collect(self, naming), @directories)
    rescue SystemStackError
      raise Error, "#{path}:1:1: nested too deeply to analyze"
    end
  end
end
