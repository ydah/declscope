# frozen_string_literal: true

require "pathname"

module SkillEmbed
  class Targets
    USER_DIRS = {
      "github-copilot" => ".copilot",
      "claude-code" => ".claude",
      "cursor" => ".cursor",
      "codex" => ".codex",
      "gemini" => ".gemini",
      "antigravity" => ".gemini/antigravity"
    }.freeze

    attr_reader :root, :dirs

    def initialize(scope: "project", agents: [], dir: nil)
      raise ArgumentError, "unknown scope #{scope.inspect}" unless %w[user project].include?(scope)
      raise ArgumentError, "empty directory" if dir == ""

      selectors = agents.empty? ? ["detected"] : agents.flat_map { |a| a.split(",").map(&:strip) }.reject(&:empty?)
      unknown = selectors - USER_DIRS.keys - %w[all detected]
      raise ArgumentError, "unknown agent #{unknown.first.inspect}" unless unknown.empty?
      raise ArgumentError, "no agent selected" if selectors.empty?

      if dir
        @dirs = [File.expand_path(dir)]
        return
      end

      @root = project_root if scope == "project"
      locations = USER_DIRS.keys.to_h { |name| [name, location(name)] }
      selected = selectors.flat_map do |selector|
        case selector
        when "all" then locations.values
        when "detected" then locations.values.select { |path| File.directory?(path) }
        else locations.fetch(selector)
        end
      end
      selected = locations.values if selected.empty?
      @dirs = selected.uniq.map { |path| File.join(path, "skills") }
      @dirs.each { |path| check_path(path) } if root
    end

    private

    def location(name)
      return File.join(root, name == "claude-code" ? ".claude" : ".agents") if root

      if name == "claude-code"
        config = ENV["CLAUDE_CONFIG_DIR"].to_s.strip.split(File::PATH_SEPARATOR).first
        return File.expand_path(config) if config && !config.empty?
      end
      File.join(Dir.home, USER_DIRS.fetch(name))
    end

    def project_root
      cwd = Pathname.pwd
      bound = cwd.ascend.find { |dir| (dir / ".git").exist? } || cwd
      chosen = cwd.ascend.find do |dir|
        dir == bound || (dir / ".agents").directory? || (dir / ".claude").directory?
      end
      if File.identical?(chosen, Dir.home)
        raise ArgumentError, "project is the home directory, use --scope user or --dir"
      end

      chosen.realpath.to_s
    end

    def check_path(path)
      parent = Pathname(path)
      parent = parent.parent until parent.exist? || parent.symlink? || parent.root?
      relative = parent.realpath.relative_path_from(Pathname(root))
      raise ArgumentError, "#{path} is outside the project root" if relative.each_filename.first == ".."
    end
  end
end
