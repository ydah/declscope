# frozen_string_literal: true

require "optparse"
require "json"
require_relative "report"
require_relative "query"
require_relative "changes"
require_relative "workspace"

module Declscope
  class CLI
    COMMANDS = %w[baseline survey inspect shrink dead check explain contract map rename snapshot doctor trace].freeze
    HELP = <<~TEXT
      Without a command, report uses of private declarations from other files.

      Commands:
        check FILES       Report findings at these files or reached from them
        baseline          Record the current findings, so that only new ones are reported
        survey            Summarize the project
        inspect DIR       Show the namespaces and declarations of one directory
        explain LOCATION  Show how a use or declaration resolves, at PATH:LINE[:COLUMN] or by name
        contract FILE     Show what a file keeps private, who uses it and what it borrows
        map MODULE        Draw the private uses around a module
        rename LOCATION NAME
                          Rename a private declaration and every use of it
        shrink            List public methods that could be private
        dead              List private declarations that nothing refers to or reads, and delete methods and variables with --fix
        snapshot, trace, doctor
                          Record and check runtime evidence
        server, lsp, mcp  Answer commands, editors and agents from memory
        skill             Install the skills for agents

      Options:
    TEXT
    # Commands about runtime evidence. They neither report nor fix.
    EVIDENCE = %w[snapshot doctor trace].freeze
    # Commands whose arguments name one location, file or module instead of paths to report.
    QUESTIONS = %w[explain contract map].freeze
    # Commands that can leave out files with syntax errors.
    TOLERANT = [nil, "check", "survey", "inspect", "shrink", "dead", *QUESTIONS].freeze

    # workspaces: returns the workspace a long-lived server keeps for a root and options.
    def initialize(workspaces: nil)
      @workspaces = workspaces
    end

    def run(argv)
      parse!(argv)
      return 0 if @done
      return unchanged(argv) if @since && !(@changes = Changes.new(Project.root, @since)).relevant?

      workspace = @workspaces&.call(File.realpath(Project.root), @config && File.realpath(@config), @tests)
      files = workspace || Workspace.new(config: @config, tests: @tests)
      @project = files.project(allow_errors: @allow_errors)
      @project.skipped.each_value { |message| $stderr.puts "declscope: left out #{message}" }
      return evidence(argv) if EVIDENCE.include?(@command)

      return rename(workspace, argv) if @command == "rename"

      @paths = select_paths(argv)
      @sources = @project.sources.select { |file| selected?(file.path) }
      $stderr.puts "declscope: nothing was checked, because no source file is selected" if @sources.empty? && !measuring? && !QUESTIONS.include?(@command)
      [*@project.filter_warnings, *@project.sources.map(&:packs).uniq.flat_map(&:warnings).uniq].each { |message| $stderr.puts "declscope: #{message}" }
      baseline = @command == "baseline"
      fixes = @command == "inspect" ? :preview : [nil, "check"].include?(@command)
      fixes = !workspace.nil? if QUESTIONS.include?(@command)
      options = { baseline: !baseline, fixes:, shrink: @shrink, dead: @command == "dead" }
      analysis = workspace ? workspace.analyze(@project, **options) : Analysis.new(@project, **options)
      return measure(analysis) if measuring?
      return answer(Query.new(analysis), argv) if QUESTIONS.include?(@command)

      results = analysis.diagnostics.select { |d| selected?(d.path) || (@command == "check" && related?(d)) }
      results = since(analysis, results, files) if @changes
      @changes&.configs(@config)&.each do |name|
        $stderr.puts "declscope: #{name} changed. --since leaves out findings that only the configuration brings about, so run a full check too"
      end
      if (unknown = analysis.unreferenced&.unknown&.size.to_i).positive?
        $stderr.puts "declscope: left out #{Declscope.count(unknown, "declaration")} that a gem that is not installed or not locked may use"
      end
      if @command == "dead" && results.any? && Packs.lockfile(@project.root).empty?
        raise ArgumentError, "dead --fix needs a Gemfile.lock, as a gem may use what is listed" if @fix && unlocked?

        $stderr.puts "declscope: without a Gemfile.lock no gem was read, and one may use what is listed"
      end
      if @command == "shrink" && (published = analysis.published.select { |file| selected?(file.path) }).any?
        $stderr.puts "declscope: left out #{Declscope.count(published.size, "file")} of gems, whose public methods other code may call. List directories under internal to check them"
      end
      @project.empty_internal.each { |dir| $stderr.puts "declscope: internal: #{dir} is no directory with source files" } if @shrink
      baseline ? record(results) : report(analysis, results)
    rescue OptionParser::ParseError, ArgumentError => e
      $stderr.puts "declscope: #{e.message}#{" (want one of #{@formats.join(", ")})" if e.is_a?(OptionParser::InvalidArgument)}"
      2
    rescue Errno::EPIPE
      # Ruby ends quietly when the reader of standard output has gone, as in declscope | head.
      raise
    rescue Error, SystemCallError, IOError => e
      Declscope.reason(e).each_line(chomp: true) { |line| $stderr.puts "declscope: #{line}" }
      $stderr.puts "declscope: pass --allow-errors to leave such files out" if e.is_a?(ParseError) && TOLERANT.include?(@command)
      1
    end

    private

    def parse!(argv)
      @command = argv.shift if COMMANDS.include?(argv.first)
      @tests = true
      @shrink = @command == "shrink" ? :only : @command == "baseline"
      @format = measuring? ? "markdown" : "text"
      parser.parse!(argv)
      return if @done
      raise ArgumentError, "--diff requires --fix" if @diff && !@fix && @command != "rename"
      raise ArgumentError, "rename expects PATH:LINE[:COLUMN] or a declaration, and a new name" if @command == "rename" && argv.size != 2
      raise ArgumentError, "inspect expects one directory" if @command == "inspect" && !(argv.one? && File.directory?(argv.first))
      raise ArgumentError, "#{@command} expects one argument" if QUESTIONS.include?(@command) && !argv.one?
    end

    def evidence(argv)
      case @command
      when "snapshot"
        require_relative "snapshot"
        output = File.expand_path(@output || Evidence::SNAPSHOT, @project.root)
        count, unloaded = Snapshot.run(@project, output:)
        puts "Recorded #{Declscope.count(count, "module")} in #{output}"
        puts "#{Declscope.count(unloaded, "module")} did not load; declscope doctor shows where" if unloaded.positive?
      when "doctor"
        require_relative "doctor"
        data = Doctor.new(@project).report(packs: @packs)
        puts @format == "json" ? JSON.pretty_generate(data) : Doctor.text(data)
      when "trace"
        raise ArgumentError, "usage: declscope trace merge [DIR]" unless argv.first == "merge"

        require_relative "trace"
        dir = File.expand_path(argv[1] || "tmp/declscope/trace", @project.root)
        output = File.expand_path(@output || Evidence::TRACE, @project.root)
        puts "Recorded #{Declscope.count(Trace.merge(dir, output), "call")} in #{output}"
      end
      0
    end

    def select_paths(argv)
      return [@project.root] if QUESTIONS.include?(@command)

      (argv.empty? ? ["."] : argv).map do |path|
        File.realpath(path)
      rescue Errno::ENOENT
        near = DidYouMean::SpellChecker.new(dictionary: COMMANDS).correct(path).first if defined?(DidYouMean)
        raise ArgumentError, "no such command, file or directory: #{path}#{"\nDid you mean?  #{near}" if near}"
      end
    end

    # The report without an analysis, which could find nothing.
    def unchanged(argv)
      select_paths(argv)
      output = @diff ? "" : Report.render(@format, [])
      puts output unless output.empty?
      0
    end

    # The findings at changed lines, and those that the changes brought about elsewhere.
    def since(analysis, results, files)
      return results if results.all? { |d| @changes.touches?(d) }

      session = files.session
      @changes.before.each { |path, text| session.open(path, text) }
      users = ->(findings) { findings.flat_map(&:related).to_set { |use| use[:path] } }
      earlier = analysis.before(session.project(allow_errors: :file)).diagnostics.group_by(&:signature).transform_values(&users)
      results.select { |d| @changes.touches?(d) || !earlier[d.signature]&.superset?(users.call([d])) }
    end

    def related?(finding)
      finding.related.any? { |u| selected?(u[:path]) }
    end

    def answer(query, argv)
      target = argv.first
      data, text = case @command
                   when "explain" then explain(query, target)
                   when "contract"
                     contract = query.contract(relative(target))
                     [contract, query.contract_text(contract)]
                   when "map" then [nil, query.map(target)]
                   end
      puts @format == "json" && data ? JSON.pretty_generate(data) : text
      0
    end

    # The path, line and column of PATH:LINE[:COLUMN], or nil for the name of a declaration.
    def locate(target)
      path, line, column = target.match(/\A(.+?):(\d+)(?::(\d+))?\z/)&.captures
      [relative(path), line.to_i, column&.to_i] if path
    end

    def rename(workspace, argv)
      target, name = argv
      analysis = workspace ? workspace.analyze(@project) : Analysis.new(@project, fixes: false)
      query = Query.new(analysis)
      location = locate(target)
      sites = location ? query.subjects_at(*location) : [query.named(target)]
      raise ArgumentError, "no declaration or use at #{target}" if sites.empty?
      raise ArgumentError, "#{target} has #{sites.map { |s| s.decl.name }.join(', ')}: add a column" if sites.size > 1

      site = sites.first
      label = site.label
      begin
        edits = analysis.rename(site, name, force: @force)
      rescue Analysis::Doubt => e
        raise ArgumentError, "#{e.message}. With --force, rename the uses that are certain and list what to check"
      end
      caution = analysis.rename_caution(site, name)
      if @force
        places = analysis.index.suspects(site.decl).map { |place| "  #{place}" }
        $stderr.puts "declscope: these may also refer to #{site.decl.name}:", places if places.any?
        $stderr.puts "declscope: code in #{site.decl.owner} or a related module refers to names it computes" if analysis.index.computed?(site.decl)
      end
      $stderr.puts "declscope: #{caution}" if caution
      if @diff
        edits.group_by(&:file).each { |file, group| print Fix.diff(file, group) }
      else
        write(Fix.merge(edits))
        files = edits.map(&:file).uniq.size
        puts "Renamed #{label} to #{name} at #{edits.size} place#{'s' if edits.size > 1} in #{files} file#{'s' if files > 1}"
      end
      0
    end

    def explain(query, target)
      location = locate(target)
      pairs = location ? query.uses_at(*location) : []
      unless pairs.empty?
        data = pairs.map { |use, site| query.explain_use(use, site) }
        return [data, data.map { |item| query.explain_text(item) }.join("\n")]
      end
      site = location ? query.declaration_at(*location) : query.named(target)
      raise ArgumentError, "no declaration or use at #{target}" unless site

      data = query.scope_of(site)
      [data, query.scope_text(data)]
    end

    def relative(path) = Project.relative(path, @project.root, Dir.pwd)

    def measure(analysis)
      require_relative "measure"
      dirs = @project.packages.keys.select { |dir| selected?(dir, directory: true) }
      measure = Measure.new(analysis, @sources, packages: dirs)
      puts @command == "survey" ? measure.survey(@format) : measure.inspect_package(@format)
      0
    end

    def report(analysis, results)
      # Only these tell whether a finding has a fix.
      if @fix || %w[json rdjson].include?(@format)
        @command == "dead" ? (kept = analysis.remove(results) unless unlocked?) : analysis.verify(results)
      end
      if @fix
        apply(results)
        results.reject! { |d| d.edits.any? }
        results = results.map { |d| (reason = kept&.fetch(d, nil)) ? d.dup.tap { |own| own.message = "#{d.message}. Kept, as #{reason}" } : d }
      end
      display(analysis, results) unless @diff
      if results.any? && (@diff || @format == "text")
        where = @diff ? "without an automatic fix" : "in #{Declscope.count(results.map(&:path).uniq.size, "file")}"
        $stderr.puts "declscope: #{Declscope.count(results.size, "finding")} #{where}"
      end
      results.empty? ? 0 : 3
    end

    # Whether the project has gems but no lockfile that tells which.
    def unlocked?
      names = Dir.children(@project.root)
      names.grep(/\A(?:Gemfile|gems\.rb|.+\.gemspec)\z/).any? && (names & %w[Gemfile.lock gems.locked]).empty?
    end

    def measuring? = %w[survey inspect].include?(@command)

    def selected?(path, directory: false)
      full = path == "." ? @project.root : File.join(@project.root, path)
      if @command == "inspect"
        return @paths.include?(directory ? full : File.dirname(full))
      end

      @paths.any? { |dir| full == dir || full.start_with?(File.join(dir, "")) }
    end

    def parser
      OptionParser.new do |opts|
        opts.banner = "Usage: declscope [COMMAND] [options] [paths]\n\n#{HELP}"
        if TOLERANT.include?(@command)
          skipped = @command == "survey" ? :package : :file
          opts.on("--allow-errors", "Leave out each #{skipped} with a syntax error") { @allow_errors = skipped }
        end
        opts.on("--config PATH", "Use only this YAML configuration") { |v| @config = v }
        opts.on("--[no-]test", "Include tests (default on)") { |v| @tests = v }
        if @command == "rename"
          opts.on("--diff", "Preview without writing") { @diff = true }
          opts.on("--force", "Rename even if other code may refer to it, and list that code") { @force = true }
        elsif %w[snapshot trace].include?(@command)
          opts.on("-o PATH", "Write to PATH") { |v| @output = v }
        elsif @command == "baseline"
          opts.on("--[no-]shrink", "Include overpublic candidates") { |v| @shrink = v }
          opts.on("-o PATH", "Write a single baseline") { |v| @output = File.expand_path(v) }
          opts.on("--merge", "Preserve packages outside the selection") { @merge = true }
          opts.on("--prune", "Drop entries that are resolved and add none") { @prune = true }
        else
          @formats = if measuring? then %w[markdown json]
                     elsif @command == "map" then %w[text]
                     elsif QUESTIONS.include?(@command) || @command == "doctor" then %w[text json]
                     else Report::FORMATS
                     end
          opts.on("--format FORMAT", @formats, @formats.join(", ")) { |v| @format = v }
        end
        opts.on("--packs", "Also compare pack claims with the snapshot") { @packs = true } if @command == "doctor"
        unless measuring? || %w[baseline rename].include?(@command) || QUESTIONS.include?(@command) || EVIDENCE.include?(@command)
          opts.on("--since REV", "Report only findings that changes since a git revision touch or bring about") { |v| @since = v }
        end
        opts.on("--files", "Accepted for compatibility: check always reads its arguments as files") if @command == "check"
        if [nil, "check", "dead"].include?(@command)
          opts.on("--fix", @command == "dead" ? "Delete unused methods and variables" : "Apply safe fixes") { @fix = true }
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
      others = @project.sources.reject { |file| by_file.key?(file.path) }.to_set { |file| [file.directory, file.namespace] }
      earlier = targets.to_h { |path, _| [path, recorded(path)] }
      Baseline.write(targets, packages, others:, merge: @merge, prune: @prune, shrink: @shrink)
      targets.each do |path, keys|
        left = recorded(path)
        dropped = Declscope.count((earlier[path] - left).size, "entry", "entries")
        next puts "Dropped #{dropped} from #{path}, #{left.size} left" if @prune

        puts "Recorded #{Declscope.count(keys.uniq.size, "entry", "entries")} in #{path}"
        next if (earlier[path] - left).empty?

        puts "Dropped #{dropped} that it had#{"; --merge keeps those of files outside the run" if others.any? && !@merge}"
      end
      0
    end

    # A file to replace may be anything, such as a baseline with a conflict of git.
    def recorded(path)
      Baseline.load(path)
    rescue ArgumentError
      []
    end

    def apply(results)
      if @diff
        results.flat_map(&:edits).group_by(&:file).each { |file, edits| print Fix.diff(file, edits) }
        return
      end
      write(Fix.changes(results))
    end

    def write(changes)
      changes.each_key do |file|
        path = File.join(@project.root, file.path)
        raise Error, "#{path} changed during analysis" unless File.binread(path) == file.content.b
      end
      changes.each { |file, text| Declscope.replace(File.join(@project.root, file.path), text) }
    end

    def display(analysis, results)
      if %w[github sarif].include?(@format)
        lines = Hash.new { |known, path| known[path] = analysis.source(path)&.content.to_s.lines }
        results = results.map { |d| Report.in_characters(d) { |path| lines[path] } }
      end
      results = results.map { |d| @changes.place(d) } if @changes && !%w[text json].include?(@format)
      results = results.map { |d| Report.below(prefix, d) } if %w[github gitlab sarif].include?(@format) && prefix
      output = Report.render(@format, results)
      puts output unless output.empty?
    end

    # The project's directory in the repository that GitHub Actions or GitLab CI checked out, unless it is the top.
    def prefix
      top = ENV["GITHUB_WORKSPACE"] || ENV.fetch("CI_PROJECT_DIR", nil)
      return unless top && File.directory?(top)

      dir = Project.relative(@project.root, File.realpath(top))
      dir unless dir == "." || File.absolute_path?(dir)
    end
  end
end
