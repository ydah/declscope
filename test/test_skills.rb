require "minitest/autorun"
require "open3"
require "tmpdir"

class SkillsTest < Minitest::Test
  def test_install_and_list
    Dir.mktmpdir do |dir|
      exe = File.expand_path("../exe/declscope", __dir__)
      %w[install list].each do |command|
        out, err, status = Open3.capture3(RbConfig.ruby, exe, "skill", command, "--dir", dir)
        assert status.success?, err
        assert_equal 3, out.scan("up-to-date").size if command == "list"
      end
      %w[authoring adoption resolution].each do |name|
        text = File.read(File.join(dir, "declscope-ruby-#{name}", "SKILL.md"))
        assert_includes text, "x-embedded-by: declscope-ruby"
      end
    end
  end
end
