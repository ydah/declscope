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
end
