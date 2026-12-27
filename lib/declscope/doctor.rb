# frozen_string_literal: true

require "set"
require_relative "snapshot"

module Declscope
  # Compares the syntax-only structure (T0) with a fresh snapshot (T1). Each disagreement is
  # either an analyzer error or framework behavior that no pack describes.
  class Doctor
    # Ancestors every class has without saying so. A chain is compared up to them.
    IMPLICIT = %w[Object BasicObject].freeze

    def initialize(project)
      @sources = project.sources.to_h { |file| [file.path, file] }
      evidence = Evidence.load(project.root)
      raise ArgumentError, "no snapshot: run declscope snapshot first" unless evidence&.snapshot

      @index = Index.new(project.sources, excluded: project.excluded)
      @fresh = evidence.bind(project.sources).fresh_modules(@index.module_files)
      @stale = evidence.snapshot.fetch("modules").size - @fresh.size
      @unloaded = Snapshot.unloaded(project, @index, evidence.snapshot.fetch("modules"))
      @modules = @index.modules.reject { |name| core?(name) }.to_set
      @declarations = @index.declarations.select { |d| d.kind == :method }.to_h { |d| [[d.owner, d.level, d.name], d] }
      # An alias reports the position of the method it copies.
      @defined = @declarations.values.to_set { |d| [d.owner, d.file.path, d.line] }
    end

    def report(packs: false)
      chains = @fresh.keys.select { |name| @modules.include?(name) }.sort.map do |name|
        static = @index.chain(name, :instance).map(&:first).select { |n| @modules.include?(n) }
        runtime = @fresh[name].fetch("ancestors").take_while { |n| !IMPLICIT.include?(n) || static.include?(n) }
                              .select { |n| @modules.include?(n) }
        { module: name, agree: static == runtime || deferred?(name, static, runtime), static:, runtime: }
      end
      methods = @fresh.flat_map do |owner, data|
        data.fetch("methods").filter_map do |key, (visibility, path, line)|
          level, name = key.split(" ", 2)
          next unless path && !hook?(path, name)

          decl = @declarations[[owner, level.to_sym, name]]
          next if decl.nil? && @defined.include?([owner, path, line])

          if decl.nil?
            { method: "#{owner}#{level == 'singleton' ? '.' : '#'}#{name}", issue: "runtime only", at: "#{path}:#{line}" }
          elsif decl.visibility.to_s != visibility
            { method: "#{owner}#{level == 'singleton' ? '.' : '#'}#{name}", issue: "#{decl.visibility} in syntax, #{visibility} at runtime",
              at: "#{path}:#{line}" }
          end
        end
      end
      agreed = chains.count { |row| row[:agree] }
      result = { modules: chains.size, agreeing: agreed, stale: @stale,
                 agreement: chains.empty? ? nil : (100.0 * agreed / chains.size).round(1),
                 chains: chains.reject { |row| row[:agree] }, methods: methods.sort_by { |m| m[:method] },
                 unloaded: @unloaded.map { |name, path| { module: name, file: path } } }
      result[:packs] = pack_claims if packs
      result
    end

    # A core class or module the project only reopens. Syntax never sees its ancestors.
    def core?(name)
      !name.include?("::") && Object.const_defined?(name) && Object.const_source_location(name) == []
    end

    # A concern that includes concerns leaves them, and what they hand over, to the class that includes it.
    def deferred?(name, static, runtime)
      missing = static - runtime
      left = missing.select { |mod| concern?(mod) }
      concern?(name) && static - missing == runtime &&
        (missing - left - left.flat_map { |mod| @index.chain(mod, :instance).map(&:first) + @index.handed_over(mod) }).empty?
    end

    def concern?(name)
      @fresh.dig(name, "singleton")&.any? { |mod, _| mod == "ActiveSupport::Concern" }
    end

    def hook?(path, name)
      file = @sources[path]
      file && file.packs.hook?(name.to_sym)
    end

    def pack_claims
      @index.claims.filter_map do |owner, level, name, visibility, macro|
        data = @fresh[owner] or next
        actual = data.fetch("methods")["#{level} #{name}"]&.first
        next if actual.nil? || actual == visibility.to_s

        { method: "#{owner}#{level == :singleton ? '.' : '#'}#{name}", macro:, claimed: visibility, runtime: actual }
      end
    end

    def self.text(data)
      out = +"ancestor chains: #{data[:agreeing]} of #{data[:modules]} fresh project modules agree"
      out << " (#{data[:agreement]}%)" if data[:agreement]
      out << ", #{data[:stale]} stale\n"
      data[:chains].each do |row|
        out << "  #{row[:module]}\n    syntax:  #{row[:static].join(', ')}\n    runtime: #{row[:runtime].join(', ')}\n"
      end
      out << "methods: #{Declscope.count(data[:methods].size, "disagreement")}\n"
      data[:methods].each { |m| out << "  #{m[:method]}: #{m[:issue]} (#{m[:at]})\n" }
      out << "not loaded: #{Declscope.count(data[:unloaded].size, "module")}\n"
      data[:unloaded].group_by { |m| File.dirname(m[:file]) }.sort.each { |dir, list| out << "  #{dir}: #{list.size}\n" }
      if data[:packs]
        out << "pack claims: #{Declscope.count(data[:packs].size, "disagreement")}\n"
        data[:packs].each { |p| out << "  #{p[:method]}: #{p[:macro]} claims #{p[:claimed]}, runtime has #{p[:runtime]}\n" }
      end
      out
    end
  end
end
