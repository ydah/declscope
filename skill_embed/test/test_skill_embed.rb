# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/skill_embed"

class SkillEmbedTest < Minitest::Test
  DIGEST = "sha256:b899d17b90272404a4abed72c9e93779d2902f4912a2bbc06562df023bb2638e"
  PROBE = <<~MANIFEST
    ---
    name: probe-skill
    description: A skill used to compare two implementations of the digest.
    ---

    # Probe
  MANIFEST

  def setup
    @root = Dir.mktmpdir
    @src = File.join(@root, "source")
    @dest = File.join(@root, "dest")
    @probe = File.join(@src, "probe-skill")
    @copy = File.join(@dest, "probe-skill")
    FileUtils.mkdir_p(File.join(@probe, "b"))
    {"SKILL.md" => PROBE, "a.md" => "a\n", "ab.md" => "ab\n", "b.md" => "top level b\n",
     "b/c.md" => "inside b\n"}.each do |path, data|
      File.binwrite(File.join(@probe, path), data)
    end
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_reference_digest
    assert_equal DIGEST, SkillEmbed::SkillSet.from_dir(@src).fetch("probe-skill").digest
  end

  def test_manifest_round_trip
    samples = ["# Body\n", "---\n---\nBody", "\xef\xbb\xbf---\r\nlicense: 'MIT'\r\ntext: |\r\n  x-embedded-by: me\r\n---\r\n本文"]
    samples.each do |original|
      stamp = {by: "examplelint", version: "v1", at: "2026-12-19T12:00:00Z", digest: DIGEST}
      stamped = SkillEmbed::Manifest.new(original).stamp(**stamp)
      assert_includes stamped, "x-embedded-at: \"2026-12-19T12:00:00Z\"\n"
      assert_equal DIGEST, SkillEmbed::Manifest.new(stamped).fields["x-embedded-digest"]
      assert_equal stamped, SkillEmbed::Manifest.new(stamped).stamp(**stamp)
      assert_equal original.delete_prefix("---\n---\n").b, SkillEmbed::Manifest.new(stamped).normalize
    end
  end

  def installer(source = @src, **options)
    set = SkillEmbed::SkillSet.from_dir(source)
    SkillEmbed::Installer.new(set, tool_name: "examplelint", version: "v1", **options)
  end

  def cli(*arguments, subject: installer, status: 0)
    actual = nil
    out, err = capture_io { actual = subject.intercept(["skill", *arguments]) }
    assert_equal status, actual, err
    assert_empty err if status.zero?
    out
  end

  def custom(command, *args, **options)
    cli(command, "--dir", @dest, *args, **options)
  end

  def test_lifecycle_and_force
    assert_match(/probe-skill\s+missing/, custom("ls"))
    assert_includes custom("install", "--dry-run"), "would be installed"
    refute_path_exists @dest
    assert_includes custom("install"), "installed"
    assert_equal DIGEST, SkillEmbed::SkillSet.digest_dir(@copy)
    assert_includes custom("list"), "up-to-date"
    assert_includes custom("install"), "skipped"
    File.binwrite(File.join(@copy, ".DS_Store"), "junk")
    assert_includes custom("list"), "up-to-date"

    File.binwrite(File.join(@probe, "new"), "new")
    assert_includes custom("list"), "outdated"
    assert_includes custom("install"), "updated"
    File.binwrite(File.join(@copy, "new"), "local")
    assert_includes custom("list"), "modified"
    assert_includes custom("install", status: 1), "--force"
    assert_includes custom("remove"), "skipped"
    assert_equal "local", File.binread(File.join(@copy, "new"))
    assert_includes custom("install", "-f"), "updated"
    assert_includes custom("uninstall"), "removed"
    refute_path_exists @copy
  end

  def test_foreign_and_partial_install
    custom("install", subject: installer(tool_name: "another-tool"))
    assert_includes custom("list"), "foreign"
    add_skill("other")
    assert_includes custom("install", status: 1), "installed"
    assert_path_exists File.join(@dest, "other")
    assert_includes custom("uninstall", "probe-skill"), "skipped"
    assert_includes custom("remove", "--force", "probe-skill"), "removed"
    assert_path_exists File.join(@dest, "other")
    refute_path_exists @copy
  end

  def test_sweep_only_unchanged_orphans
    %w[gone edited foreign].each { |name| add_skill(name) }
    custom("install", "foreign", subject: installer(tool_name: "another-tool"))
    custom("install", "gone", "edited")
    FileUtils.cp_r(File.join(@dest, "gone"), File.join(@dest, ".old-rescue"))
    File.binwrite(File.join(@dest, "edited", "SKILL.md"), "mine")
    next_version = installer(@probe)
    assert_match(/gone\s+orphaned/, custom("ls", subject: next_version))
    custom("install", "probe-skill", subject: next_version)
    assert_path_exists File.join(@dest, "gone")
    assert_includes custom("install", "--dry-run", subject: next_version), "would be removed"
    assert_path_exists File.join(@dest, "gone")
    custom("install", "--force", subject: next_version)
    refute_path_exists File.join(@dest, "gone")
    %w[edited foreign .old-rescue].each { |name| assert_path_exists File.join(@dest, name) }
  end

  def test_named_orphan
    add_skill("gone")
    custom("install")
    custom("remove", "gone", subject: installer(@probe))
    refute_path_exists File.join(@dest, "gone")
    assert_path_exists @copy
  end

  def test_name_checks_and_unrelated_files
    File.binwrite(File.join(@src, ".DS_Store"), "junk")
    assert_equal ["probe-skill"], SkillEmbed::SkillSet.from_dir(@src).keys
    File.binwrite(File.join(@probe, ".DS_Store"), "junk")
    assert_raises(ArgumentError) { installer }
    %w[../escape x/y .hidden].each do |name|
      dir = add_skill("candidate", "---\nname: #{name}\n---\n")
      assert_raises(ArgumentError) { installer(dir) }
    end
    Dir.mkdir(@dest)
    assert_raises(ArgumentError) { installer(@dest) }
  end

  def test_case_collisions
    %w[PROBE-skill probe-skill].each do |name|
      add_skill("candidate", "---\nname: #{name}\n---\n")
      assert_raises(ArgumentError) { installer }
    end
  end

  def test_project_detected_and_all
    Dir.mkdir(File.join(@root, ".git"))
    nested = File.join(@root, "nested")
    FileUtils.mkdir_p(File.join(nested, ".claude"))
    Dir.chdir(@probe) do
      out = cli("list", "--agent", "all", "--agent", "codex,cursor")
      assert_equal 2, out.scan(/missing/).size
      assert_includes out, "Project root: #{File.realpath(@root)}"
    end
    Dir.chdir(nested) do
      cli("install")
      assert_path_exists ".claude/skills/probe-skill"
      refute_path_exists ".agents"
    end
  end

  def test_project_refuses_home_and_user_scope_honors_claude_config
    saved = ENV.to_hash.slice("HOME", "USERPROFILE", "CLAUDE_CONFIG_DIR")
    ENV["HOME"] = ENV["USERPROFILE"] = @root
    ENV["CLAUDE_CONFIG_DIR"] = [@dest, @src].join(File::PATH_SEPARATOR)
    Dir.chdir(@root) do
      cli("install", "--agent", "codex", status: 1)
      cli("install", "--agent", "claude-code", "--scope", "user")
      assert_path_exists File.join(@dest, "skills", "probe-skill")
      refute_path_exists ".agents"
    end
  ensure
    %w[HOME USERPROFILE CLAUDE_CONFIG_DIR].each { |key| ENV[key] = saved[key] }
  end

  def test_project_links
    project = File.join(@root, "project")
    Dir.mkdir(project)
    Dir.mkdir(@dest)
    Dir.chdir(project) do
      symlink(@dest, ".agents")
      cli("install", "--agent", "codex", status: 1)
      refute_path_exists File.join(@dest, "skills")
      Dir.mkdir("shared")
      symlink("shared", ".claude")
      cli("install", "--agent", "claude-code")
      assert_path_exists "shared/skills/probe-skill"
    end
  end

  def test_foreign_install_with_symlink_is_repairable
    custom("install")
    symlink(@src, File.join(@copy, "link"))
    assert_includes custom("ls"), "foreign"
    custom("install", "--force")
    refute_path_exists File.join(@copy, "link")
    assert_path_exists @probe
  end

  def test_mode_repair_without_force
    skip "no POSIX executable bits" if Gem.win_platform?

    File.binwrite(File.join(@probe, "run"), "#!/bin/sh\n")
    custom("install")
    script = File.join(@copy, "run")
    assert_equal 0o755, File.stat(script).mode & 0o777
    File.chmod(0o644, script)
    assert_includes custom("ls"), "outdated"
    custom("install")
    assert File.executable?(script)
  end

  def test_intercept
    assert_nil installer.intercept(["--verbose", "skill"])
    assert_nil installer.intercept(["\xff".b])
    assert_includes cli("help"), "--agent"
    assert_includes cli("install", "--help"), "probe-skill"
    cli("bad-command", status: 1)
    ["--dir", "--scope", "--agent"].each { |key| cli("install", key, "", status: 1) }
    custom("install", "unknown", status: 1)
    custom("install", "--agent", "unknown", status: 1)
    refute_path_exists @dest
  end

  def test_restore_after_failed_rename
    custom("install")
    assert_raises(Errno::ENOENT) { installer.send(:replace, File.join(@dest, "missing-stage"), @copy) }
    assert_equal DIGEST, SkillEmbed::SkillSet.digest_dir(@copy)
  end

  def test_failed_write_reports_no_success
    File.binwrite(@dest, "not a directory")
    refute_includes custom("install", status: 1), "installed"
    assert_equal "not a directory", File.binread(@dest)
  end

  def test_symlinked_skill_and_orphan
    Dir.mkdir(@dest)
    other = File.join(@root, "other")
    cli("install", "--dir", other)
    original = File.join(other, "probe-skill")
    symlink(original, @copy)
    symlink(original, File.join(@dest, "not-ours"))
    assert_includes custom("list"), "up-to-date"
    custom("uninstall")
    assert_path_exists File.join(@dest, "not-ours")
    assert_path_exists original
    refute_path_exists @copy
  end

  def test_missing_digest_is_foreign
    custom("install")
    file = File.join(@copy, "SKILL.md")
    File.binwrite(file, File.binread(file).sub(DIGEST, ""))
    assert_includes custom("ls"), "foreign"
  end

  def test_no_metadata
    custom("install", subject: installer(metadata: false))
    assert_equal PROBE, File.binread(File.join(@copy, "SKILL.md"))
    assert_includes custom("ls"), "foreign"
  end

  def test_custom_executable_rule
    skip "no POSIX executable bits" if Gem.win_platform?

    custom_rule = installer(executable: ->(path, _) { path == "b/c.md" })
    custom("install", subject: custom_rule)
    assert File.executable?(File.join(@copy, "b/c.md"))
    assert_includes custom("ls", subject: custom_rule), "up-to-date"
    assert_includes custom("ls"), "outdated"
  end

  def test_invalid_arguments_are_not_used_as_paths
    custom("install", "--fo", status: 1)
    cli("install", "--dir", "\xff".b, status: 1)
    refute_path_exists @dest
  end

  private

  def symlink(source, dest)
    File.symlink(source, dest)
  rescue Errno::EPERM, Errno::EACCES, NotImplementedError
    skip "symlinks unavailable"
  end

  def add_skill(name, source = "# No frontmatter\n")
    dir = File.join(@src, name)
    FileUtils.mkdir_p(dir)
    File.binwrite(File.join(dir, "SKILL.md"), source)
    dir
  end
end
