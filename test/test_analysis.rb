# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "minitest/mock"
require "declscope"
require "declscope/query"

class AnalysisTest < Minitest::Test
  def analyze(files)
    Dir.mktmpdir do |root|
      files.each do |file, text|
        FileUtils.mkdir_p(File.dirname(File.join(root, file)))
        File.write(File.join(root, file), text)
        File.chmod(0o755, File.join(root, file)) if text.start_with?("#!")
      end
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

  def test_the_modes_of_unused
    code = "class Item\n  # declscope:private\n  private def rest = 1\n  # declscope:shared\n  def open = rest\n  # declscope:ignore boundary\n  private def last = open\nend\n"
    { "strict" => [[2, 1], [4, 1], [6, 0]], "loose" => [[4, 0], [6, 0]], "off" => [] }.each do |mode, expected|
      results = analyze(".declscope.yaml" => "rules: {unused: #{mode}}", "item.rb" => code)
      assert_equal expected, results.select { |d| d.rule == "unused" }.map { |d| [d.line, d.edits.size] }, mode
      assert(results.all? { |d| d.column == 3 })
    end
  end

  def test_a_mistake_in_a_directive_can_be_ignored
    code = "%sclass Item\n  # declscope:shraed\n%s  private def rest = 1\n\n  # declscope:shraed\n  private def last = rest\nend\n"
    ignore = "# declscope:ignore directive\n"
    { ["", ""] => [2, 5], ["", "  #{ignore}"] => [6], ["#{ignore}\n", ""] => [] }.each do |places, lines|
      results = analyze("item.rb" => format(code, *places))
      assert_equal lines.map { |line| ["directive", line, 1] }, results.map { |d| [d.rule, d.line, d.column] }, places
    end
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

  def test_a_scope_on_an_override_for_the_superclass_that_calls_it
    files = { "a.rb" => "class Base; def run = f; private def f = 1; end",
              "b.rb" => "class Child < Base\n  # declscope:shared(ancestors)\n  private def f = 2\nend" }
    assert_empty analyze(files)
    wide = analyze(files.merge("b.rb" => files["b.rb"].sub("ancestors", "test, ancestors")))
    assert_equal ["surplus"], wide.map(&:rule)
  end

  def test_misspellings_get_a_suggestion
    message = analyze("a.rb" => "class A\n  # declscope:shard\n  private def f = 1\nend").first.message
    assert_equal "unknown directive declscope:shard. Did you mean shared?", message
    error = assert_raises(ArgumentError) { analyze(".declscope.yaml" => "rules: {boundry: on}", "a.rb" => "") }
    assert_match(/Did you mean boundary\?\z/, error.message)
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

  def test_mixins_of_the_same_classes_are_relatives
    files = { "sign.rb" => "module Sign\n  private def token = 1\nend",
              "bill.rb" => "module Bill; def run = token; end",
              "user.rb" => "class User\n  include Sign\n  include Bill\nend" }
    needs = -> { analyze(files).select { |d| d.rule == "boundary" }.map { |d| d.subject.needed.to_s } }
    assert_equal ["shared(descendants)"], needs.call
    files["guest.rb"] = "class Guest; include Bill; end"
    assert_equal ["shared(ancestors)"], needs.call
    files["robot.rb"] = "class Robot; include Sign; end"
    assert_equal ["shared(bill)"], needs.call
  end

  # A mixin the class itself includes stays an ancestor.
  def test_chains_decide_before_shared_includers
    results = analyze("host.rb" => "class Host\n  include Mixin\n  private def work = 1\nend",
                      "mixin.rb" => "module Mixin; def run = work; end")
    assert_equal ["shared(ancestors)"], results.map { |d| d.subject.needed.to_s }
  end

  def test_rspec_blocks_in_a_helper_method_have_their_own_self
    files = { "helper.rb" => "class Helper\n  private def login = 1\nend",
              "macros.rb" => "class Macros < Helper; def signed_in = it(\"works\") { login }; end" }
    assert_empty analyze(files)
    files[".declscope.yaml"] = "packs: {disable: [rspec]}"
    assert_equal ["boundary"], analyze(files).map(&:rule)
  end

  # How a class can get a mixin other than by naming it in its own body.
  def test_mixins_added_from_outside_the_class
    mixin = "module Sign\n  private def token = 1\nend"
    { "Host.include Sign" => "class Host; def run = token; end",
      "[Host, Other].each { |k| k.prepend(Sign) }" => "class Host; def run = token; end\nclass Other; end",
      "module Hook; def self.included(base) = base.include(Sign); end" => "class Host; include Hook; def run = token; end",
      "class Sign::Base; include Sign; class Low < self; def run = token; end; end" => "" }.each do |setup, host|
      results = analyze("sign.rb" => mixin, "setup.rb" => setup, "host.rb" => host)
      assert_equal ["shared(descendants)"], results.map { |d| d.subject.needed.to_s }, setup
    end
  end

  def test_core_classes_a_project_reopens_keep_their_ancestors
    results = analyze("num.rb" => "class Numeric\n  private def scale = 1\nend",
                      "int.rb" => "class Integer; def run = scale; end")
    assert_equal ["shared(descendants)"], results.map { |d| d.subject.needed.to_s }
  end

  # Each case once made a fix that did not settle, and with it every other fix of the run was dropped.
  def test_fixes_settle
    { "shared(caller)" => { "kit_test.rb" => "class Kit\n  private def go = 1\nend",
                            "caller_test.rb" => "class Kit; def run = go; end" },
      "shared(20180917_create)" => { "a.rb" => "class A\n  private def go = 1\nend",
                                     "20180917_create.rb" => "class A; def run = go; end" },
      "shared(descendants)" => { "a.rb" => "class A\n  delegate :go, to: :b, private: true\nend",
                                 "b.rb" => "class B < A; def run = go; end" },
      "shared(b, c)" => { "a.rb" => "class A\n  private attr_reader :x, :y\nend",
                          "b.rb" => "class A; def b = x; end", "c.rb" => "class A; def c = y; end" },
      "shared(b)" => { "a.rb" => "class A\n  private\n  def go = @go ||= 1\nend",
                       "b.rb" => "class A; def run = go; end" } }.each do |scope, files|
      edits = analyze(files).flat_map(&:edits).uniq
      assert_equal ["# declscope:#{scope}"], edits.map { |e| e.text.strip }
      path = edits.first.file.path
      assert_empty analyze(files.merge(path => Declscope::Fix.changes([Struct.new(:edits).new(edits)]).values.first))
    end
  end

  def test_a_call_of_what_ruby_defines_means_no_class_below
    mixin = "module Schema\n  def read = load('schema.rb')\n  def write = dump(1)\nend\n"
    below = "class Format\n  include Schema\n  private\n  def load(path) = path\n  def dump(path) = path\nend\n"
    assert_equal ["method Format#dump"], analyze("schema.rb" => mixin, "format.rb" => below).map { |d| d.message[/method \S+/] }
    above = "class Json < Format\n  def go = load(1)\nend\n"
    assert_equal ["method Format#load"], analyze("json.rb" => above, "format.rb" => below).map { |d| d.message[/method \S+/] }
  end

  def test_a_method_that_a_call_names
    script = "private def repo = 1\n"
    ["alias repo owner", "alias_method :repo, :owner", "define_method(:repo) { 1 }"].each do |line|
      tree = "class Tree\n  def owner = 1\n  #{line}\n  def go = repo\nend\n"
      assert_empty analyze("console.rb" => script, "tree.rb" => tree), line
      files = { "tree.rb" => tree.sub("  def owner", "  private\n  def owner"), "leaf.rb" => "class Leaf < Tree\n  def run = repo\nend\n" }
      assert_equal ["method Tree#repo"], analyze(files).map { |d| d.message[/method \S+/] }, line
      assert_empty analyze(files.merge("tree.rb" => files["tree.rb"].sub("  #{line}", "  # declscope:shared(descendants)\n  #{line}"))), line
    end
  end

  def test_a_test_that_sets_the_variable_uses_its_own
    suite = "class SuiteTest\n  def setup = @user = 1\n  def test_user = @user\nend\n"
    assert_empty analyze("a_test.rb" => suite, "b_test.rb" => suite)
    assert_equal ["a_test.rb"], analyze("a_test.rb" => suite, "b_test.rb" => "class SuiteTest\n  def test_more = @user\nend\n").map(&:path)
    assert_equal ["a.rb"], analyze("a.rb" => suite, "b.rb" => suite).map(&:path)
  end

  def test_a_file_that_defines_the_method_uses_its_own
    script = "private def ask = 1\nask\n"
    assert_empty analyze("a.rb" => script, "b.rb" => script)
    assert_empty analyze("a.rb" => "@done = 1\n[1].each { @done }\n", "b.rb" => "@done = 2\n[1].each { @done }\n")
    assert_equal ["c.rb"], analyze("a.rb" => script, "b.rb" => script, "c.rb" => "ask\n").flat_map { |d| d.related.map { |use| use[:path] } }
    # super reaches the definition of the other file.
    %w[super super()].each do |call|
      files = { "a.rb" => "class A\n  private def go = 1\nend", "b.rb" => "class B < A\n  private def go = #{call}\nend" }
      assert_equal ["b.rb"], analyze(files).flat_map { |d| d.related.map { |use| use[:path] } }, call
    end
    # A variable has one declaration, whichever files assign it.
    assert_equal 1, analyze("a.rb" => "class A\n  def initialize = @x = 1\nend", "b.rb" => "class A\n  def set = @x = 2\nend").size
    # Constructors of two files that set it belong to two classes or versions, which their other methods read.
    files = { "a.rb" => "class A\n  def initialize = @x = 1\nend", "b.rb" => "class A\n  def initialize = @x = 2\n  def get = @x\nend" }
    assert_empty analyze(files)
    assert_equal ["c.rb"], analyze(files.merge("c.rb" => "class B < A\n  def get = @x\nend")).flat_map { |d| d.related.map { |use| use[:path] } }
  end

  def test_variables_of_overridden_methods
    base = "class A\n  def get\n    @x ||= 1\n  end\n%s\nend"
    sub = "class B < A\n  def get\n    @x ||= %s\n  end\n%s\nend"
    count = ->(more, value, rest) { analyze("a.rb" => format(base, more), "b.rb" => format(sub, value, rest)).size }
    assert_equal 0, count.("", "2", "")
    assert_equal 1, count.("", "super", "")
    assert_equal 1, count.("  def reset = @x = nil", "2", "")
    assert_equal 1, count.("", "2", "  def reset = @x = nil")
    assert_equal 1, count.("  delegate :size, to: :@x", "2", "")
    assert_equal 1, count.("  def self.peek(other) = other.instance_variable_get(:@x)", "2", "")
    assert_equal 1, analyze("a.rb" => "class A\n  attr_accessor :x\n  def initialize = @x = 1\nend", "b.rb" => "class B < A\n  def x = @x || 2\nend").size
    assert_equal 1, analyze("a.rb" => format(base, ""), "b.rb" => "class B < A\n  def other = @x\nend").size
  end

  def test_the_directive_for_a_class_that_may_use_a_declaration
    Dir.mktmpdir do |root|
      File.write(File.join(root, "a.rb"), "class A\n  def get = @x ||= 1\nend\n")
      File.write(File.join(root, "b.rb"), "class B < A\nend\n")
      query = Declscope::Query.new(Declscope::Analysis.new(Declscope::Project.new(root: File.realpath(root))))
      answer = query.can_use(query.named('A#@x'), "b.rb")
      assert_equal ["descendants", "# declscope:shared(descendants)"], answer.values_at(:relation, :directive)
    end
  end

  def test_executables_without_an_extension
    Dir.mktmpdir do |root|
      add = lambda do |path, text, mode = 0o755|
        FileUtils.mkdir_p(File.dirname(File.join(root, path)))
        File.write(File.join(root, path), text)
        File.chmod(mode, File.join(root, path))
      end
      add.call("lib/tool.rb", "class Tool\n  private\n\n  def helper = 1\n\n  def unused = 2\nend\n", 0o644)
      loader = "class Loader\n  def initialize = @size = 1\nend\ndef exit = Loader.new\nexit\n"
      add.call("bin/one", "#!/usr/bin/env ruby\nTool.new.send(:helper)\n#{loader}")
      add.call("bin/two", "#!/usr/bin/env ruby\nclass Loader\n  def size = @size\nend\nexit\n")
      add.call("bin/console", "#!/usr/bin/env ruby\ndef reload! = 1\nIRB.start\n")
      add.call("bin/shell", "#!/bin/sh\n# not ruby (\n")
      add.call("bin/secret", "", 0o111)
      add.call("LICENSE", "#!/usr/bin/env ruby (\n", 0o644)
      project = Declscope::Project.new(root:)
      assert_equal %w[bin/console bin/one bin/two lib/tool.rb], project.sources.map(&:path).sort
      assert_empty Declscope::Analysis.new(project).diagnostics.map(&:message)
      assert_equal ["Tool#unused"], Declscope::Analysis.new(project, dead: true).diagnostics.map { |d| d.message[/\S+\z/] }
      File.write(File.join(root, "bin/one"), "#!/usr/bin/env ruby\nTool.class_eval { helper }\n")
      add.call("bin/shell", "#!/usr/bin/env ruby\nclass Tool\n  def go = helper\nend\n")
      assert_equal 1, Declscope::Analysis.new(Declscope::Project.new(root:)).diagnostics.size
      add.call("bin/one", "#!/usr/bin/env ruby\n#{loader}")
      add.call("lib/loader.rb", "class Loader\n  def width = @size\nend\n", 0o644)
      sizes = Declscope::Analysis.new(Declscope::Project.new(root:)).sites.select { |site| site.decl.name == "@size" }
      assert_equal [["lib/loader.rb"]], sizes.map { |site| site.uses.map { |use| use.file.path } }
    end
  end

  def test_top_level_methods_of_files_that_the_library_does_not_load
    code = "def find(name) = name\nfind(1)\n"
    use = "class Page\n  def show = find(1)\nend\n"
    reported = lambda do |declared, used|
      Dir.mktmpdir do |root|
        { declared => code, used => use }.each do |path, text|
          FileUtils.mkdir_p(File.dirname(File.join(root, path)))
          File.write(File.join(root, path), text)
        end
        Declscope::Analysis.new(Declscope::Project.new(root:)).diagnostics.size
      end
    end
    { "Rakefile" => "lib/page.rb", "lib/tasks/s3.rake" => "app/page.rb", "script/import.rb" => "lib/page.rb",
      "spec/find_spec.rb" => "lib/page.rb", "a/test/helper.rb" => "a/lib/page.rb" }.each { |pair| assert_equal 0, reported.call(*pair), pair }
    { "Rakefile" => "lib/tasks/page.rake", "lib/globals.rb" => "script/page.rb", "find.rb" => "lib/page.rb", "script/import.rb" => "script/a/page.rb",
      "a/spec/spec_helper.rb" => "spec/page_spec.rb" }.each { |pair| assert_equal 1, reported.call(*pair), pair }
  end

  def test_a_directive_on_private_constant_leaves_the_body_of_the_class_alone
    files = { "a.rb" => "class A\n  class Low\n    private def go = @go = 1\n    def run = go\n  end\n  private_constant :Low\nend",
              "b.rb" => "class A; X = Low.new.run; end" }
    fixed = files["a.rb"].sub("  private_constant", "  # declscope:shared(b)\n  private_constant")
    assert_equal [fixed], Declscope::Fix.changes(analyze(files)).values
    assert_empty analyze(files.merge("a.rb" => fixed))
    inside = analyze(files.merge("a.rb" => fixed, "c.rb" => "class A::Low; def z = @go; end"))
    assert_equal ["A::Low\#@go"], inside.map { |d| d.subject.key }
  end

  def test_a_fix_in_a_class_named_through_another
    files = { "a.rb" => "module A; class B; end; end", "b.rb" => "module A\n  class B::C\n    private def work = 1\n  end\nend",
              "c.rb" => "class D < A::B::C; def go = work; end" }
    assert_equal ["    # declscope:shared(descendants)\n"], analyze(files).flat_map(&:edits).map(&:text)
  end

  def test_a_constant_hidden_and_shown_and_hidden_again
    files = { "a.rb" => "class A\n  class Low; end\n  private_constant :Low\n  public_constant :Low\nend",
              "b.rb" => "class A; private_constant :Low; end", "c.rb" => "class A; X = Low; end" }
    assert_equal [files["a.rb"].index("  private_constant")], analyze(files).flat_map(&:edits).map(&:start)
  end

  def test_a_declaration_within_a_line_is_fixed_above_the_line
    files = { "a.rb" => "class A\n  def initialize\n    x, @go = 1, 2\n  end\nend", "b.rb" => "class A; def z = @go; end" }
    fixed = files["a.rb"].sub("    x,", "    # declscope:shared(b)\n    x,")
    assert_equal [fixed], Declscope::Fix.changes(analyze(files)).values
    assert_empty analyze(files.merge("a.rb" => fixed))
  end

  def test_no_directive_below_a_line_that_a_backslash_continues
    use = "class A; def z = @go; end"
    ["return", "puts 1,"].product(["\n", "\r\n"]) do |head, newline|
      results = analyze("a.rb" => "class A\n  def initialize\n    #{head} \\\n      @go = 1\n  end\nend".gsub("\n", newline), "b.rb" => use)
      assert_equal [[]], results.map(&:edits), head
    end
    after_comment = "class A\n  def initialize\n    # run \\\n    @go = 1\n  end\nend"
    refute_empty analyze("a.rb" => after_comment, "b.rb" => use).flat_map(&:edits)
  end

  def test_the_file_that_hides_a_constant_may_use_it
    files = { "low.rb" => "class A\n  class Low; end\nend", "top.rb" => "class A\n  X = Low\n  private_constant :Low\nend" }
    assert_empty analyze(files)
    results = analyze(files.merge("z.rb" => "class A; Z = Low; end"))
    assert_equal ['constant A::Low is private to namespace "low", but is used from namespace "z" (needs shared(z))'], results.map(&:message)
  end

  def test_a_rename_that_uncovers_a_class_of_another_script_leaves_the_others
    loader = "#!/usr/bin/env ruby\nclass Loader\n  def initialize = @iter = 1\n  def go = @iter\nend\n"
    files = { ".declscope.yaml" => "rules: {naming: {qualify: always, fix: true}}", "bin/one" => loader, "bin/two" => loader,
              "base.rb" => "class Base\n  private def base_work = 1\nend\n", "child.rb" => "class Child < Base\n  def go = base_work\nend\n" }
    fixable = analyze(files).select { |d| d.edits.any? }
    assert_includes fixable.map { |d| [d.rule, d.path] }, ["boundary", "base.rb"]
  end

  def test_a_fix_that_does_not_settle_leaves_the_others
    files = { "a.rb" => "class A\n  class Low\n    private def go = 1\n    def run = go\n  end\nend",
              "b.rb" => "class A\n  private_constant :Low\nend", "c.rb" => "class C\n  private def go = 1\nend",
              "d.rb" => "class D < C; def run = go; end", "e.rb" => "class A; X = Low; end" }
    fixed = analyze(files).to_h { |d| [d.path, d.edits.any?] }
    assert_equal({ "a.rb" => false, "c.rb" => true }, fixed)
  end

  def test_the_modes_of_surplus
    files = { "sub.rb" => "class Sub < Item; def go = [rest, open]; end\n" }
    wide = "class Item\n  # declscope:shared\n  private def rest = 1\nend\n"
    mixed = "# declscope:shared\n\nclass Item\n  private def rest = 1\n  private def last = 1\n  def run = last\nend\nclass Free\n  def go(item) = item.instance_eval { rest }\nend\n"
    { "strict" => [[2], [5]], "loose" => [[2], []], "off" => [[], []] }.each do |mode, expected|
      lines = [wide, mixed].map do |code|
        analyze(files.merge(".declscope.yaml" => "rules: {surplus: #{mode}}", "item.rb" => code)).select { |d| d.rule == "surplus" }.map(&:line)
      end
      assert_equal expected, lines, mode
    end
  end

  def test_surplus_reports_a_name_without_uses
    results = analyze("base.rb" => "class Base\n  # declscope:shared(descendants, billing)\n  private def work = 1\nend",
                      "child.rb" => "class Child < Base; def run = work; end",
                      "billing.rb" => "class Billing; end")
    assert_equal ["surplus"], results.map(&:rule)
    assert_includes results.first.message, "surplus # declscope:shared(descendants, billing)"
  end

  def test_a_missing_namespace_comes_with_a_suggestion
    results = analyze("a.rb" => "class A\n  # declscope:shared(decendants)\n  private def a = 1\n" \
                                 "  # declscope:shared(billing)\n  private def b = 1\nend",
                      "sub/billing.rb" => "class Billing; end")
    assert_equal ["descendants?", "sub/billing?"], results.map(&:message).grep(/does not exist/).map { |m| m.split("Did you mean ").last }
    assert_equal [[2, 3], [4, 3]], results.select { |d| d.rule == "directive" }.map { |d| [d.line, d.column] }
    # One with a similar name counts only in the same directory.
    { "biling.rb" => "Did you mean biling?", "sub/biling.rb" => nil }.each do |path, hint|
      messages = analyze("a.rb" => "class A\n  # declscope:shared(billing)\n  private def a = 1\nend", path => "class Biling; end").map(&:message)
      assert_equal [hint], messages.grep(/does not exist/).map { |m| m[/Did you mean .*/] }, path
    end
  end

  def test_defaults_may_admit_relations
    config = "defaults:\n  private_methods: shared(ancestors, descendants)\n"
    files = { ".declscope.yaml" => config, "a.rb" => "class A\n  private def one = @x = 1\n  # declscope:private\n  private def two = 2\nend",
              "b.rb" => "class B < A\n  def go = one + two + @x\nend", "c.rb" => "class A\n  def open = one\nend" }
    results = analyze(files)
    assert_equal ['ivar A#@x', "method A#one", "method A#two"], results.map { |d| d.message[/\A\w+ A#@?\w+/] }.sort
    one = results.find { |d| d.message.start_with?("method A#one") }
    assert_equal 'method A#one is shared(descendants, ancestors) by default, but is used from namespace "c" (needs shared(descendants, c))', one.message
    assert one.edits.any?
    assert_equal ['ivar A#@x', "method A#two"], analyze(files.merge("c.rb" => "class C; end")).map { |d| d.message[/\A\w+ A#@?\w+/] }.sort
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

  def test_how_messages_name_declarations_and_namespaces
    files = { "a.rb" => "# declscope:private\n\nclass A\n  LIMIT = 1\n  private_constant :LIMIT\n  @seen = 1\n  private_class_method def self.make = 1\n  def go = 1\nend",
              "b.rb" => "class B < A\n  def x = LIMIT\n  def self.y = [make, @seen]\nend",
              "sub/a.rb" => "class C < A\n  def self.y = make\nend", "core.rb" => "# declscope:core\n\nclass D < A\n  def self.y = make\nend" }
    results = analyze(files)
    all, one = 'namespace "(core)", "b", "sub/a"', 'namespace "b"'
    expected = { "constant A" => all, "constant A::LIMIT" => one, "class ivar A.@seen" => one, "singleton method A.make" => all }.map do |label, users|
      "#{label} is declared private by the file's # declscope:private, but is used from #{users} (needs shared(descendants))"
    end
    assert_equal expected, results.map(&:message)
    assert_equal ['used here, in namespace "b"', 'used here, in namespace "(core)"', 'used here, in namespace "sub/a"'], results.last.related.map { |use| use[:message] }
    places = { "# declscope:private\nclass A\n  LIMIT" => "# declscope:private on A", "class A\n  # declscope:private\n  LIMIT" => "# declscope:private" }
    places.each do |start, by|
      messages = analyze(files.merge("a.rb" => files["a.rb"].sub(/\A.*?LIMIT/m, start))).map(&:message)
      assert_includes messages, "constant A::LIMIT is declared private by #{by}, but is used from namespace \"b\" (needs shared(descendants))"
    end
    files["a.rb"] = files["a.rb"].delete_prefix("# declscope:private\n\n")
    edited = analyze(files).flat_map(&:edits).map { |edit| [edit.start, edit.text] }
    assert_equal [[files["a.rb"].index("  LIMIT"), "  # declscope:shared(descendants)\n"]], edited.first(1)
  end

  def test_a_directive_for_what_syntax_may_not_see_is_not_unused
    code = "class A\n  # declscope:ignore boundary\n  private def work = 1\n\n  # declscope:ignore boundary\n  private def rest = 1\nend"
    assert_equal [[2, 3], [5, 3]], analyze("a.rb" => code).map { |d| [d.line, d.column] }
    assert_equal [2], analyze("a.rb" => code, "view.erb" => "<%= rest %>").map(&:line)
  end

  def test_compat_keeps_go_scopes
    files = { ".declscope.yaml" => "compat: declscope",
              "base.rb" => "class Base\n  # declscope:shared(descendants)\n  private def work = 1\nend",
              "child.rb" => "class Child < Base; def run = work; end" }
    assert_includes analyze(files).map(&:message).join, "not available with compat: declscope"
    files["base.rb"] = "class Base\n  private def work = 1\nend"
    assert_equal ["# declscope:shared"], analyze(files).flat_map(&:edits).map { |e| e.text.strip }
  end

  def test_how_many_names_a_directive_lists
    files = { "a.rb" => "class A\n  LIMIT = 1\n  private_constant :LIMIT\nend" }
    users = %w[b c d e].to_h { |name| ["#{name}.rb", "class A; def #{name} = LIMIT; end"] }
    needs = ->(count, config = "{}") { analyze(files.merge(users.first(count).to_h, ".declscope.yaml" => config)).first.subject.needed.to_s }
    assert_equal ["shared(b, c, d)", "shared"], [needs.call(3), needs.call(4)]
    assert_equal ["shared", "shared(b)"], [0, 1].map { |max| needs.call(1, "rules: {scopes: {max_names: #{max}}}") }
  end

  def test_what_is_wrong_with_a_directive
    { "ignore ,boundary" => "empty rule name in declscope:ignore", "namespace" => "declscope:namespace requires a name",
      "shared(test)" => "malformed # declscope:shared(test) in a test file: write # declscope:shared" }.each do |text, message|
      assert_equal [message], analyze("a_test.rb" => "# declscope:#{text}\n\nclass ATest; end").map(&:message)
    end
    { "# declscope:core x\n\nclass A; end" => "# declscope:core takes no argument",
      "# declscope:core()\n\nclass A; end" => "# declscope:core takes no argument",
      "class A; end # declscope:core" => "declscope:core must appear before the first statement",
      "# declscope:core\n# declscope:namespace base\n\nclass A; end" => "conflicting namespace directives: a core file's namespace is the core",
      "class A\n  private def work = 1 # declscope:private work\nend" => "# declscope:private takes no argument",
      "class A\n  private def work = 1 # declscope:shared used by fixtures\nend" => "# declscope:shared takes no argument",
      "class A\n  private def work = 1 # declscope:shared ../my-lib/b, test\nend" => "malformed # declscope:shared ../my-lib/b, test: write # declscope:shared(../my-lib/b, test)",
      "Other.attr_reader :size # declscope:shared" => "misplaced declscope:shared: no declaration here for it to bind to" }.each do |text, message|
      assert_equal [message], analyze("a.rb" => text).map(&:message), text
    end
    # A namespace belongs to the file, whatever follows it.
    assert_empty analyze("a.rb" => "# declscope:namespace base\nputs 1\n")
  end

  def test_the_modes_of_unused_for_a_scope_below_another
    code = "# declscope:shared\nclass A\n  # declscope:shared\n  private def work = 1\nend\n"
    use = { "b.rb" => "class B < A; def run = work; end" }
    { "strict" => 2, "loose" => 2, "off" => 0 }.each do |mode, count|
      found = analyze(use.merge("a.rb" => code, ".declscope.yaml" => "rules: {surplus: off, unused: #{mode}}"))
      assert_equal ["unused # declscope:shared: it already has shared scope"] * count, found.map(&:message), mode
    end
    assert_equal ["unused # declscope:shared: it reaches no declaration"], analyze("a.rb" => "items.each do\n  # declscope:shared\n  def work = 1\nend\n").map(&:message)
  end

  def test_an_ignore_beside_a_name_that_does_not_exist
    code = "class A\n  # declscope:ignore directive\n  # declscope:shared(nope)\n  private def work = 1\nend\n"
    assert_empty analyze("a.rb" => code, "b.rb" => "class B < A; def run = work; end").select { |d| d.rule == "directive" }
  end

  def test_namespaces_of_files_that_are_left_out
    Dir.mktmpdir do |root|
      { "a.rb" => "# declscope:shared(b, c, c_spec)\nprivate def work = 1\n", "b.rb" => "class (", "c_spec.rb" => "class (" }.each do |path, text|
        File.write(File.join(root, path), text)
      end
      missing = -> { Declscope::Analysis.new(Declscope::Project.new(root:, allow_errors: :file)).diagnostics.map(&:message).grep(/does not exist/) }
      # Whether the file is a test is known only from the configuration, so both names count.
      assert_empty missing.call
      File.delete(File.join(root, "c_spec.rb"))
      assert_equal 1, missing.call.size
    end
  end

  def test_a_recorded_name_is_not_renamed
    files = { "lib/base.rb" => "class A\n  private def work = 1\n  def run = work\nend\n",
              ".declscope.yaml" => "rules: {naming: {qualify: always, fix: true}}\nbaseline: base.yaml\n" }
    edits = lambda do |package|
      analyze(files.merge("base.yaml" => "packages: {#{package}: {boundary: {base: ['A#work']}}}\n")).flat_map { |d| d.edits.map(&:text) }
    end
    assert_empty edits.call("lib")
    assert_equal %w[base_work base_work], edits.call("app")
  end

  def test_fix_scope_shared
    files = { "base.rb" => "class Base\n  private def work = 1\nend",
              "a.rb" => "Base.class_eval { }\nclass A < Base; def run = work; end" }
    assert_equal ["# declscope:shared(descendants)"], analyze(files).flat_map(&:edits).map { |e| e.text.strip }
    files[".declscope.yaml"] = "rules: {scopes: {fix_scope: shared}}"
    assert_equal ["# declscope:shared"], analyze(files).flat_map(&:edits).map { |e| e.text.strip }
  end

  def test_packs_can_be_disabled
    files = { "base.rb" => "class Base\n  private def check = 1\nend",
              "child.rb" => "class Child < Base\n  before_action :check\nend" }
    assert_equal ["boundary"], analyze(files).map(&:rule)
    files[".declscope.yaml"] = "packs: {disable: [activesupport]}"
    assert_empty analyze(files)
  end

  # A method that overrides another without super keeps the variable that only these two name.
  def test_a_variable_of_a_method_that_overrides_another
    { "def memo = @memo ||= 2" => 0, "def memo = @memo && @memo" => 0, "def memo = @memo ||= (memo; 2)" => 0, "def memo = @memo ||= 2\n  def other = super" => 0,
      "def memo = (super; @memo ||= 2)" => 1, "def memo = @memo ||= 2\n  def other = [@memo, @memo]" => 1, "def other = @memo ||= 2" => 1,
      "def memo\n    def other = @memo ||= 2\n  end" => 1 }.each do |code, count|
      found = analyze(".declscope.yaml" => "defaults: {instance_variables: private}",
                      "base.rb" => "class Base\n  def memo = @memo ||= 1\nend\n", "child.rb" => "class Child < Base\n  #{code}\nend\n")
      assert_equal count, found.size, code
    end
  end

  def test_empty_files_do_not_ask_for_names
    files = { ".declscope.yaml" => "rules: {naming: {qualify: ondemand}}", "a.rb" => "class Other; private def m = 1; def go = m; end" }
    assert_empty analyze(files.merge("b.rb" => "# nothing yet\n"))
    assert_equal ["qualify"], analyze(files.merge("b.rb" => "1\n")).map(&:rule)
  end

  def test_mistakes_in_a_pack
    assert_equal 'pack name "Work flow" must be lowercase', assert_raises(ArgumentError) { Declscope::Pack.new("Work flow", 1) }.message
    pack = Declscope::Pack.new("workflow", 1)
    { "unknown reflection kind :constant" => -> { pack.reflect(:step, kind: :constant) },
      "unknown self_is :other" => -> { pack.block(:step, self_is: :other) },
      "unknown macro uses key :all" => -> { pack.macro(:step, uses: { all: true }) } }.each do |message, mistake|
      assert_equal message, assert_raises(ArgumentError, &mistake).message
    end
  end

  # The uses reach the variable of the superclass, whose scope alone admits them.
  def test_a_scope_on_a_variable_that_a_superclass_has
    Dir.mktmpdir do |root|
      { "p.rb" => "class P\n  def initialize = @x = 1\nend\n", "c.rb" => "class C < P\n  # declscope:shared\n  def go = @x = 2\nend\n",
        "u.rb" => "class C; def z = @x; end\n", ".declscope.yaml" => "defaults: {instance_variables: private}\n" }
        .each { |path, text| File.write(File.join(root, path), text) }
      found = Declscope::Analysis.new(Declscope::Project.new(root:)).diagnostics
      assert_equal [["c.rb", "surplus"], ["p.rb", "boundary"]], found.map { |finding| [finding.path, finding.rule] }
      assert_equal "surplus shared scope on ivar C\#@x: private suffices", found.first.message
    end
  end

  def test_locked_gems_ship_packs
    Dir.mktmpdir do |home|
      gem_dir = File.join(home, "gems", "dsl-1.0.0")
      FileUtils.mkdir_p(File.join(gem_dir, "lib/declscope/packs"))
      File.write(File.join(gem_dir, "lib/declscope/packs/dsl.rb"), <<~PACK)
        Declscope::Pack.define("dsl", version: 1) do
          applies_to gem: "dsl", versions: ">= 2"
          macro :step, uses: { positional: true }
          macro :expose, defines: { names: :positional }
          macro :note, defines: { names: :keywords }
          inherits "Flow", superclass: "Base", include: "Steps"
          inherits "Task", include: %w[Steps Runs]
        end
      PACK
      spec = Gem::Specification.new { |g| g.name = "dsl"; g.version = "1.0.0" }
      spec.full_gem_path = gem_dir
      Gem::Specification.stub(:find_by_name, spec) do
        Dir.mktmpdir do |root|
          File.write(File.join(root, "Gemfile.lock"), "GEM\n  specs:\n    dsl (1.0.0)\n")
          File.write(File.join(root, ".declscope.yaml"), "packs: {enable: [dsl]}")
          packs = Declscope::Packs.for({ "packs" => { "enable" => %w[dsl rspec] } }, root)
          assert_equal %w[ruby activesupport rails rspec minitest dsl], packs.packs.map(&:name)
          assert_equal [[true, false], [false, true], [false, false]], %i[step expose note].map { |name| packs.macro(name).then { |macro| [macro.positional, macro.defines || false] } }
          assert_equal [[:superclass, "Base"], [:include, "Steps"]], packs.ancestry("Flow")
          assert_equal [[:include, "Steps"], [:include, "Runs"]], packs.ancestry("Task")
          without = Declscope::Packs.for({ "packs" => { "disable" => %w[dsl rails] }, "uses" => { "callbacks" => ["on_step"] } }, root)
          assert_equal [%w[ruby activesupport rspec minitest callbacks], true, nil], [without.packs.map(&:name), without.macro(:on_step).positional, without.macro(:step)]
          assert_equal ["pack dsl expects dsl >= 2, but the lockfile has 1.0.0"], packs.warnings
          %w[enable disable].each { |key| assert_raises(ArgumentError) { Declscope::Packs.for({ "packs" => { key => ["nope"] } }, root) } }
        end
      end
    end
  end
end
