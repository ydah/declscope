# frozen_string_literal: true

require "optparse"
require "json"

module Declscope
  class CLI
    def run(argv)
      parse!(argv)
      return 0 if @done

      @project = Project.new(config: @config, tests: @tests, allow_errors: @allow_errors)
      @paths = (argv.empty? ? ["."] : argv).map { |path| File.realpath(path) }
      @sources = @project.sources.select { |file| selected?(file.path) }
      @project.sources.map { |file| Packs.for(file.config, @project.root) }.uniq
              .flat_map(&:warnings).uniq.each { |message| warn "declscope: #{message}" }
      baseline = @command == "baseline"
      fixes = @command == "inspect" ? :preview : @command.nil?
      analysis = Analysis.new(@project, baseline: !baseline, fixes:, shrink: @shrink)
      return measure(analysis) if measuring?

      results = analysis.diagnostics.select { |d| selected?(d.path) }
      baseline ? record(results) : report(analysis, results)
    rescue OptionParser::ParseError, ArgumentError => e
      warn "declscope: #{e.message}"
      2
    rescue Error, SystemCallError, IOError => e
      warn "declscope: #{e.message}"
      1
    end

    private

    def parse!(argv)
      @command = argv.shift if %w[baseline survey inspect shrink].include?(argv.first)
      @tests = true
      @shrink = @command == "shrink" ? :only : @command == "baseline"
      @format = measuring? ? "markdown" : "text"
      parser.parse!(argv)
      return if @done
      raise ArgumentError, "--diff requires --fix" if @diff && !@fix
      raise ArgumentError, "inspect expects one directory" if @command == "inspect" && !(argv.one? && File.directory?(argv.first))
    end

    def measure(analysis)
      require_relative "measure"
      dirs = @project.packages.keys.select { |dir| selected?(dir, directory: true) }
      measure = Measure.new(analysis, @sources, packages: dirs)
      puts @command == "survey" ? measure.survey(@format) : measure.inspect_package(@format)
      0
    end

    def report(analysis, results)
      analysis.verify(results)
      if @fix
        apply(results)
        results.reject! { |d| d.edits.any? }
      end
      display(results) unless @diff
      results.empty? ? 0 : 3
    end

    def measuring? = %w[survey inspect].include?(@command)

    def selected?(path, directory: false)
      full = File.expand_path(path, @project.root)
      if @command == "inspect"
        return @paths.include?(directory ? full : File.dirname(full))
      end

      @paths.any? { |dir| full == dir || full.start_with?(File.join(dir, "")) }
    end

    def parser
      OptionParser.new do |opts|
        opts.banner = "Usage: declscope [baseline|survey|inspect|shrink|skill] [options] [paths]"
        if @command == "survey"
          opts.on("--allow-errors", "Skip packages containing syntax errors") { @allow_errors = true }
        end
        opts.on("--config PATH", "Use only this YAML configuration") { |v| @config = v }
        opts.on("--[no-]test", "Include tests (default on)") { |v| @tests = v }
        if @command == "baseline"
          opts.on("--[no-]shrink", "Include overpublic candidates") { |v| @shrink = v }
          opts.on("-o PATH", "Write a single baseline") { |v| @output = File.expand_path(v) }
          opts.on("--merge", "Preserve packages outside the selection") { @merge = true }
        else
          formats = measuring? ? %w[markdown json] : %w[text json github]
          opts.on("--format FORMAT", formats, formats.join(", ")) { |v| @format = v }
        end
        unless @command
          opts.on("--fix", "Apply safe fixes") { @fix = true }
          opts.on("--diff", "Preview --fix without writing") { @diff = true }
        end
        opts.on("-v", "--version") { puts VERSION; @done = true }
        opts.on("-h", "--help") { puts opts; @done = true }
      end
    end

    def baseline_target(file)
      path = file.config["baseline"]
      return path if path && !File.basename(path).match?(/\A\.declscope-baseline\.ya?ml\z/)

      cwd = File.join(Dir.pwd, "")
      unless File.join(@project.root, file.path).start_with?(cwd)
        raise ArgumentError, "baseline outside the working directory requires -o"
      end
      path&.start_with?(cwd) ? path : File.expand_path(".declscope-baseline.yaml")
    end

    def record(results)
      targets = {}
      protected_paths = @project.sources.map { |source| File.join(@project.root, source.path) }.to_set
      protected_paths.merge(@project.sources.flat_map(&:config_paths))
      by_file = @sources.to_h do |file|
        path = @output || baseline_target(file)
        if protected_paths.include?(path)
          raise ArgumentError, "refusing to overwrite a source or config: #{path}"
        end
        targets[path] ||= []
        [file.path, path]
      end
      results.each { |d| targets.fetch(by_file.fetch(d.path)) << d.key if d.key }
      packages = by_file.keys.map { |path| File.dirname(path) }.uniq
      Baseline.write(targets, packages, merge: @merge, shrink: @shrink)
      targets.each { |path, keys| puts "Recorded #{keys.uniq.size} entries in #{path}" }
      0
    end

    def apply(results)
      if @diff
        results.flat_map(&:edits).group_by(&:file).each { |file, edits| print Fix.diff(file, edits) }
        return
      end
      changes = Fix.changes(results)
      changes.each_key do |file|
        path = File.join(@project.root, file.path)
        raise Error, "#{path} changed during analysis" unless File.binread(path) == file.content.b
      end
      changes.each do |file, text|
        path = File.join(@project.root, file.path)
        Tempfile.create(".declscope", File.dirname(path)) do |temp|
          temp.binmode
          temp.write(text)
          temp.chmod(File.stat(path).mode & 0o777)
          temp.close
          File.rename(temp.path, path)
        end
      end
    end

    def display(results)
      case @format
      when "json"
        puts JSON.generate(results.map(&:as_json))
      when "github"
        results.each do |d|
          path = escape(d.path).gsub(",", "%2C").gsub(":", "%3A")
          puts "::error file=#{path},line=#{d.line},col=#{d.column},title=#{d.rule}::#{escape(d.message)}"
        end
      else
        results.each do |d|
          puts "#{d.path}:#{d.line}:#{d.column}: #{d.message}"
          d.related.each { |u| puts "#{u[:path]}:#{u[:line]}:#{u[:column]}: \t#{u[:message]}" }
        end
      end
    end

    def escape(text)
      text.gsub("%", "%25").gsub("\r", "%0D").gsub("\n", "%0A")
    end
  end
end
