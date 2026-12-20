# frozen_string_literal: true

require "prism"
require_relative "directive"
require_relative "namespace"
require_relative "index"

module Declscope
  class Source
    attr_reader :root, :config_paths, :path, :config, :content, :result, :identity, :directives, :errors, :bindings,
                :facts

    def initialize(root, path, content, config, test, config_paths)
      @config_paths = config_paths
      @root, @path, @config, @test = root, path, config, test
      @result = Prism.parse(content, filepath: path, version: "latest")
      @content = result.source.source
      first = result.value.statements.body.first&.start_line || Float::INFINITY
      @generated = result.comments.any? do |comment|
        comment.location.start_line < first && comment.location.slice.match?(/DO NOT EDIT|auto-generated/i)
      end
      return if @generated

      if (error = result.errors.first)
        raise Error, "#{path}:#{error.location.start_line}:#{error.location.start_column + 1}: #{error.message}"
      end
      @identity = [File.dirname(path), Namespace.from_path(path, test)]
      binder = Directive::Binder.new(self, first)
      @errors = binder.errors
      @bindings = binder.bindings
      @directives = binder.directives
      @identity = binder.identity if binder.identity
      @named = !binder.identity.nil?
      @own = @identity
      @empty = result.value.statements.body.empty?
      @facts = Index::Facts.collect(self)
      # Facts and directives hold all later analysis needs. Dropping the tree keeps sources small
      # enough to cache and to pass between processes.
      @result = nil
    end

    def test? = @test
    def empty? = @empty
    def included? = !@generated
    def namespace = identity.last
    def core? = namespace.empty?

    def with_content(text)
      copy = Source.new(root, path, text, config, test?, config_paths)
      copy.subject = @subject if @subject
      copy
    end

    def match_subject(subjects)
      return if @named

      @subject = nil
      @identity = @own
      dir = File.dirname(path)
      config.dig("tests", "roots").each do |from, targets|
        next unless dir == from || dir.start_with?("#{from}/")

        suffix = dir.delete_prefix(from).delete_prefix("/")
        targets.each do |target|
          candidate = File.join(target, suffix, "#{namespace}.rb").delete_prefix("./")
          if subjects.key?(candidate)
            self.subject = subjects[candidate]
            return
          end
        end
      end
      self.subject = subjects[File.join(dir, "#{namespace}.rb").delete_prefix("./")]
    end

    def directory?(relative)
      File.directory?(File.expand_path(relative, File.join(@root, File.dirname(path))))
    end

    protected

    def subject=(file)
      @subject = file
      @identity = file.identity if file && !@named
    end
  end
end
