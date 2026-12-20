# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "declscope"

class AnalysisTest < Minitest::Test
  def analyze(files)
    Dir.mktmpdir do |root|
      files.each { |file, text| File.write(File.join(root, file), text) }
      analysis = Declscope::Analysis.new(Declscope::Project.new(root:))
      analysis.verify
      analysis.diagnostics
    end
  end

  def test_test_files_do_not_trigger_production_ondemand
    results = analyze(".declscope.yaml" => "rules: {naming: {qualify: ondemand}}",
                      "a.rb" => "def helper = 0", "other_spec.rb" => "def second = 1")
    assert_equal ["other_spec.rb"], results.map(&:path)
  end

  def test_ignore_unused_is_order_independent
    results = analyze("a.rb" => <<~CODE)
      # declscope:ignore unused
      # declscope:ignore boundary
      private def work = 1
    CODE
    assert_empty results
  end

  def test_inherited_ignore_and_own_directive
    results = analyze("a.rb" => <<~CODE)
      # declscope:ignore unused
      class Base
        # declscope:private
        private def work = 1
      end
    CODE
    assert_empty results
  end

  def test_no_rename_of_override
    results = analyze(".declscope.yaml" => "rules: {naming: {qualify: always, fix: true}}",
                      "a.rb" => "class Base; private def f = 1; def run = f; end",
                      "b.rb" => "class Child < Base; private def f = 2; end")
    assert_equal 2, results.size
    assert_empty results.flat_map(&:edits)
  end

  def test_both_ignores_used_before_baseline
    results = analyze("a.rb" => "# declscope:ignore boundary\n\nclass A\n  # declscope:ignore\n  private def foo = 1\nend",
                      "b.rb" => "class B < A; def run = foo; end",
                      ".declscope-baseline.yaml" => 'packages: {".": {boundary: {a: ["A#foo"]}}}')
    assert_empty results
  end

  def test_possible_use_blocks_surplus_and_rename
    results = analyze(".declscope.yaml" => "rules: {naming: {qualify: always, fix: true}}",
                      "a.rb" => "class Base\n  # declscope:shared\n  private def foo = 1\nend",
                      "view.erb" => "<%= user.send(:foo) %>")
    assert_equal ["qualify"], results.map(&:rule)
    assert_empty results.flat_map(&:edits)
  end

  def test_relation_scopes_admit_subclasses_and_mixin_hosts
    results = analyze("base.rb" => "class Base\n  # declscope:shared(descendants)\n  private def work = 1\nend",
                      "child.rb" => "class Child < Base; def run = work; end",
                      "mixin.rb" => "module Mixin\n  # declscope:shared(ancestors)\n  def run = host\nend",
                      "host.rb" => "class Host\n  include Mixin\n  # declscope:shared(ancestors)\n  private def host = 1\nend")
    assert_empty results.map(&:message)
  end

  def test_surplus_reports_a_name_without_uses
    results = analyze("base.rb" => "class Base\n  # declscope:shared(descendants, billing)\n  private def work = 1\nend",
                      "child.rb" => "class Child < Base; def run = work; end",
                      "billing.rb" => "class Billing; end")
    assert_equal ["surplus"], results.map(&:rule)
    assert_includes results.first.message, "surplus # declscope:shared(descendants, billing)"
  end

  def test_scope_directive_validation
    results = analyze("a.rb" => "class A\n  # declscope:shared(missing)\n  private def a = 1\n" \
                                 "  # declscope:shared(Bad)\n  private def b = 1\nend",
                      "a_test.rb" => "# declscope:shared(test, a)\nclass ATest; end")
    messages = results.select { |d| d.rule == "directive" }.map(&:message)
    assert_includes messages, 'namespace "missing" in # declscope:shared(missing) does not exist'
    assert_includes messages, 'unknown principal "Bad" in # declscope:shared(Bad)'
    assert(messages.any? { |m| m.include?("cannot name the test principal") })
  end

  def test_compat_keeps_go_scopes
    files = { ".declscope.yaml" => "compat: declscope",
              "base.rb" => "class Base\n  # declscope:shared(descendants)\n  private def work = 1\nend",
              "child.rb" => "class Child < Base; def run = work; end" }
    assert_includes analyze(files).map(&:message).join, "not available with compat: declscope"
    files["base.rb"] = "class Base\n  private def work = 1\nend"
    assert_equal ["# declscope:shared"], analyze(files).flat_map(&:edits).map { |e| e.text.strip }
  end

  def test_fix_scope_shared
    files = { "base.rb" => "class Base\n  private def work = 1\nend",
              "a.rb" => "Base.class_eval { }\nclass A < Base; def run = work; end" }
    assert_equal ["# declscope:shared(descendants)"], analyze(files).flat_map(&:edits).map { |e| e.text.strip }
    files[".declscope.yaml"] = "rules: {scopes: {fix_scope: shared}}"
    assert_equal ["# declscope:shared"], analyze(files).flat_map(&:edits).map { |e| e.text.strip }
  end
end
