# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "declscope"

class ApiTest < Minitest::Test
  def test_analyze_returns_verified_directive_edits_by_absolute_path
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      path = File.join(root, "base.rb")
      source = "# 日本語\nclass Base\n  private def token = 1\nend\n"
      File.write(path, source)
      File.write(File.join(root, "child.rb"), "class Child < Base; def call = token; end")
      result = Declscope.analyze(root:)
      assert_equal source, result.sources.fetch(path)
      finding = result.findings.fetch(path).fetch(0)
      assert_equal ["boundary", 3, 15], [finding.rule, finding.line, finding.column]
      assert_includes finding.message, "Base#token"
      edit = finding.edit
      assert_equal source.sub("  private", "  # declscope:shared(descendants)\n  private"),
                   source.dup.bytesplice(edit.start...edit.finish, edit.text)
      assert_equal source, File.read(path)
      assert_equal result.checksum, Declscope.analyze(root:).checksum
      File.write(File.join(root, ".declscope.yaml"), "rules: { boundary: off }")
      updated = Declscope.analyze(root:)
      refute_equal result.checksum, updated.checksum
      assert_empty updated.findings
      FileUtils.mkdir_p(File.join(root, "tmp/declscope"))
      { "Gemfile.lock" => "GEM\n  specs:\n    rails (7.0.0)\n",
        "tmp/declscope/trace.json" => '{"version":1,"files":{},"calls":[]}' }.each do |name, text|
        File.write(File.join(root, name), text)
        checksum = Declscope.analyze(root:).checksum
        refute_equal updated.checksum, checksum, name
        updated = Declscope::Result.new(checksum, nil, nil)
      end
    end
  end

  def test_edits_that_would_cause_another_finding_are_left_out
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "a.rb"), "# declscope:shared\nclass A\n  # declscope:shared\n  private def work = 1\nend\n")
      File.write(File.join(dir, "b.rb"), "class B < A; def run = work; end\n")
      found = Declscope.analyze(root: File.realpath(dir)).findings.values.flatten
      assert_equal [["unused", 1, nil], ["unused", 3, nil]], found.map { |finding| [finding.rule, finding.line, finding.edit] }
    end
  end

  def test_rename_is_not_exposed_as_a_local_edit
    root = File.expand_path("fixtures/src/rename", __dir__)
    findings = Declscope.analyze(root:).findings.values.flatten
    assert_equal ["qualify"], findings.map(&:rule).uniq
    assert_empty findings.filter_map(&:edit)
  end
end
