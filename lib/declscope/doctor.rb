# frozen_string_literal: true

require "set"

module Declscope
  # Compares the syntax-only structure (T0) with a fresh snapshot (T1). Each disagreement is
  # either an analyzer error or framework behavior that no pack describes.
  class Doctor
    def initialize(project)
      evidence = Evidence.load(project.root)
      raise ArgumentError, "no snapshot: run declscope snapshot first" unless evidence&.snapshot

      @index = Index.new(project.sources, possible_names: project.excluded_names)
      @fresh = evidence.bind(project.sources).fresh_modules(@index.module_files)
      @stale = evidence.snapshot.fetch("modules").size - @fresh.size
      @modules = @index.modules.to_set
      @declarations = @index.declarations.select { |d| d.kind == :method }.to_h { |d| [[d.owner, d.level, d.name], d] }
    end

    def report(packs: false)
      chains = @fresh.keys.select { |name| @modules.include?(name) }.sort.map do |name|
        static = @index.chain(name, :instance).map(&:first).select { |n| @modules.include?(n) }
        runtime = @fresh[name].fetch("ancestors").select { |n| @modules.include?(n) }
        { module: name, agree: static == runtime, static:, runtime: }
      end
      methods = @fresh.flat_map do |owner, data|
        data.fetch("methods").filter_map do |key, (visibility, path, line)|
          level, name = key.split(" ", 2)
          next unless path

          decl = @declarations[[owner, level.to_sym, name]]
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
                 chains: chains.reject { |row| row[:agree] }, methods: methods.sort_by { |m| m[:method] } }
      result[:packs] = pack_claims if packs
      result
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
      out << "methods: #{data[:methods].size} disagreements\n"
      data[:methods].each { |m| out << "  #{m[:method]}: #{m[:issue]} (#{m[:at]})\n" }
      if data[:packs]
        out << "pack claims: #{data[:packs].size} disagreements\n"
        data[:packs].each { |p| out << "  #{p[:method]}: #{p[:macro]} claims #{p[:claimed]}, runtime has #{p[:runtime]}\n" }
      end
      out
    end
  end
end
