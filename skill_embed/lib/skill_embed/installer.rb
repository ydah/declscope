# frozen_string_literal: true

require "fileutils"
require "optparse"
require "time"
require "tmpdir"

module SkillEmbed
  class Installer
    Status = Data.define(:name, :state, :path)

    PROTECTED = {
      "modified" => "edited after installing, use --force",
      "foreign" => "installed by something else, use --force"
    }.freeze

    SHEBANG = ->(_, data) { data.start_with?("#!") }

    def initialize(skills, tool_name:, version:, metadata: true, executable: SHEBANG)
      @skills = skills
      @tool = tool_name.empty? ? File.basename($PROGRAM_NAME) : tool_name
      @version = version
      @metadata = metadata
      @executable = executable
    end

    def intercept(argv)
      return unless argv.first == "skill"

      raise ArgumentError, "argument is not UTF-8" unless argv.all? { |s| s.dup.force_encoding("UTF-8").valid_encoding? }

      _, command, *args = argv
      options = {agents: []}
      dry_run = force = false
      parser = OptionParser.new do |opts|
        opts.require_exact = true
        opts.banner = "Usage: #{@tool} skill {install|uninstall|list} [options] [skill...]"
        opts.separator "Install also removes unmodified skills no longer shipped by #{@tool}."
        opts.on("--agent AGENT", "Repeatable, comma-separated. Default: detected",
                [*Targets::USER_DIRS.keys, "all", "detected"].join(", ")) { |a| options[:agents] << a }
        opts.on("--scope SCOPE", "project (default) or user") { |s| options[:scope] = s }
        opts.on("--dir DIR", "Override the destination directory") { |d| options[:dir] = d }
        opts.on("--dry-run", "Show actions without writing") { dry_run = true }
        opts.on("-f", "--force", "Replace or remove modified and foreign copies") { force = true }
        opts.on("-h", "--help", "Show this help") { command = "help" }
        opts.separator "Embedded skills:"
        @skills.each_value { |sk| opts.separator "  #{sk.name}  #{sk.description}".rstrip }
      end
      parser.parse!(args)
      case command
      when nil, "help", "-h", "--help"
        puts parser
        return 0
      when "list", "ls", "install", "remove", "uninstall"
        targets = Targets.new(**options)
      else
        raise ArgumentError, "unknown skill subcommand #{command.inspect}"
      end

      rows = statuses(targets, args)
      puts "Project root: #{targets.root}\n\n" if targets.root
      if %w[list ls].include?(command)
        list(rows)
        return 0
      end

      apply(rows, command == "install", force, dry_run)
    rescue OptionParser::ParseError, ArgumentError, SystemCallError, IOError => e
      warn "#{@tool}: #{e.message}"
      1
    end

    private

    def apply(rows, install, force, dry_run)
      blocked = false
      rows.each do |row|
        action, reason = action_for(row.state, install, force)
        blocked = true if action == "skipped" && PROTECTED.key?(row.state)
        unless dry_run
          case action
          when "removed" then FileUtils.remove_entry(row.path)
          when "installed", "updated" then write(@skills.fetch(row.name), row.path)
          end
        end
        puts "#{dry_run ? 'would be ' : ''}#{action}\t#{row.name}\t#{row.path}#{reason && " (#{reason})"}"
      end
      blocked && install ? 1 : 0
    end

    def list(rows)
      rows.map(&:name).uniq.each do |name|
        skill = @skills[name]
        next unless skill

        puts name
        puts "  #{skill.description}" if skill.description
      end
      puts "\nSKILL\tSTATE\tPATH"
      rows.each { |row| puts [row.name, row.state, row.path].join("\t") }
    end

    def statuses(targets, names)
      selected = names.empty? ? @skills.keys : names & @skills.keys
      rows = targets.dirs.flat_map do |dir|
        current = selected.map do |name|
          path = File.join(dir, name)
          Status.new(name, state(path, @skills.fetch(name)), path)
        end
        next current unless File.directory?(dir)

        Dir.children(dir).sort.each do |name|
          next if name.start_with?(".") || @skills.key?(name)
          next unless names.empty? || names.include?(name)

          path = File.join(dir, name)
          next if File.symlink?(path) || !File.directory?(path)
          next if @skills.any? { |key, _| File.identical?(path, File.join(dir, key)) }

          current << Status.new(name, "orphaned", path) if state(path, nil) == "orphaned"
        end
        current
      end
      unknown = names - rows.map(&:name)
      raise ArgumentError, "unknown skill #{unknown.first.inspect}" unless unknown.empty?

      rows
    end

    def state(path, skill)
      return "missing" unless File.exist?(path)

      recorded = recorded_digest(path)
      return "foreign" unless recorded

      modes_match = true
      actual = SkillSet.digest_dir(path) do |relative, data, stat|
        modes_match = false if !Gem.win_platform? && @executable.call(relative, data) != (stat.mode & 0o111).positive?
      end
      return "modified" if actual != recorded
      return "orphaned" unless skill

      recorded == skill.digest && modes_match ? "up-to-date" : "outdated"
    rescue SystemCallError, ArgumentError
      "foreign"
    end

    def recorded_digest(path)
      manifest = File.join(path, "SKILL.md")
      return unless File.file?(manifest) && !File.symlink?(manifest)

      fields = Manifest.new(File.binread(manifest)).fields
      digest = fields["x-embedded-digest"]
      digest if fields["x-embedded-by"] == @tool.b && !digest.to_s.empty?
    end

    def action_for(state, install, force)
      return ["skipped", PROTECTED[state]] if !force && PROTECTED.key?(state)
      return ["skipped", "already up to date"] if !force && install && state == "up-to-date"
      return ["removed", "no longer embedded in #{@tool}"] if state == "orphaned"
      return install ? ["installed", nil] : ["skipped", "not installed"] if state == "missing"

      [install ? "updated" : "removed"]
    end

    def write(skill, path)
      parent = File.dirname(path)
      FileUtils.mkdir_p(parent)
      stage = Dir.mktmpdir(".#{skill.name}.tmp-", parent)
      begin
        skill.files.each do |relative, data|
          if @metadata && relative == "SKILL.md"
            data = Manifest.new(data).stamp(by: @tool, version: @version, at: Time.now.utc.iso8601, digest: skill.digest)
          end
          target = File.join(stage, relative)
          FileUtils.mkdir_p(File.dirname(target))
          File.binwrite(target, data)
          File.chmod(@executable.call(relative, data) ? 0o755 : 0o644, target)
        end
        replace(stage, path)
      ensure
        FileUtils.remove_entry(stage) if File.exist?(stage)
      end
    end

    def replace(stage, path)
      backup = "#{stage}.old"
      moved = File.exist?(path) || File.symlink?(path)
      File.rename(path, backup) if moved
      begin
        File.rename(stage, path)
      rescue SystemCallError
        # The backup must survive cleanup if restoring it also fails.
        File.rename(backup, path) if moved
        raise
      end
      FileUtils.remove_entry(backup) if moved
    end
  end
end
