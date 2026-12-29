# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "declscope"
require "declscope/query"

class QueryTest < Minitest::Test
  FILES = {
    "base.rb" => "class Base\n  LIMIT = 1\n  # declscope:shared(child)\n  private def work = 1\n  private def rest = work\n  def open = rest\nend\n",
    "child.rb" => "class Child < Base\n  def go = [work, rest,\n            work]\n  def on = LIMIT\nend\n",
    "deep.rb" => "class Deep < Child\n  def go = rest\nend\n",
    "mixin.rb" => "module Mixin\n  def run = rest\n  def far = missing\nend\n",
    "host.rb" => "class Host < Base\n  include Mixin\nend\n",
    "hide.rb" => "class Base\n  private_constant :LIMIT\n  def low = LIMIT\nend\n",
    "core.rb" => "# declscope:core\n\nclass Base\n  def all = [rest, 1]\nend\n",
    "again.rb" => "class Alone\n  private def own = 1\n  attr_reader :one, :two\n  private :one, :two\nend\n",
    "plain.rb" => "1\n",
    "a_spec.rb" => "class ASpec; end\n"
  }.freeze

  def query(files = FILES)
    Dir.mktmpdir do |root|
      files.each do |path, text|
        FileUtils.mkdir_p(File.dirname(File.join(root, path)))
        File.write(File.join(root, path), text)
      end
      yield Declscope::Query.new(Declscope::Analysis.new(Declscope::Project.new(root:)))
    end
  end

  def test_the_scope_of_a_declaration
    query do |q|
      text = ->(name) { q.scope_text(q.scope_of(q.named(name))) }
      assert_equal <<~TEXT, text.call("Base#rest")
        base.rb:5:15: method Base#rest
          scope: private (default)
          needs: shared
          child.rb:2:19: namespace "child", descendants, not admitted
          core.rb:4:14: namespace "(core)", no relation, not admitted
          deep.rb:2:12: namespace "deep", descendants, not admitted
          mixin.rb:2:13: namespace "mixin", descendants, not admitted
          base.rb:6:14: namespace "base", no relation, admitted
      TEXT
      assert_equal <<~TEXT, text.call("Base#work")
        base.rb:4:15: method Base#work
          scope: shared(child) (# declscope:shared(child))
          needs: shared(descendants)
          base.rb:5:22: namespace "base", no relation, admitted
          child.rb:2:13: namespace "child", descendants, admitted, also at line 3
      TEXT
    end
    query("a.rb" => "class A; private def work = 1; end\n", "b.rb" => "class B < A\n  def go = [work,\n    work,\n    work, work]\nend\n") do |q|
      assert_includes q.scope_text(q.scope_of(q.named("A#work"))), "b.rb:2:13: namespace \"b\", descendants, not admitted, also at lines 3, 4\n"
    end
  end

  def test_how_a_use_finds_its_declaration
    query do |q|
      explain = ->(*place) { q.uses_at(*place).map { |use, site| q.explain_text(q.explain_use(use, site)) }.join }
      assert_equal <<~TEXT, explain.call("mixin.rb", 2, 13)
        mixin.rb:2:13: method rest
          owner: Mixin (instance)
          1. ancestors of Mixin: Mixin
          2. not on that chain; found through Host
          declaration: method Base#rest (base.rb:5:15, private)
          evidence: static
          verdict: private does not admit namespace "mixin"
          relation: descendants
          resolve: add # declscope:shared to the declaration, or move rest to mixin.rb
      TEXT
      assert_equal <<~TEXT, explain.call("child.rb", 2, 13)
        child.rb:2:13: method work
          owner: Child (instance)
          1. ancestors of Child: Child, Base
          2. found on that chain
          declaration: method Base#work (base.rb:4:15, private)
          evidence: static
          verdict: admitted by shared(child)
          relation: descendants
      TEXT
      assert_equal 2, explain.call("child.rb", 2).scan("evidence").size
      assert_equal 2, explain.call("child.rb", 2, 1).scan("evidence").size
      hidden = explain.call("hide.rb", 3)
      assert_includes hidden, "verdict: admitted by the private_constant in hide.rb\n  relation: neither descendants nor ancestors\n"
      assert_includes explain.call("core.rb", 4), 'private does not admit namespace "(core)"'
    end
    files = { "one.rb" => "class Two\n  private def again = 1\n  def go = again\nend\n", "two.rb" => "class Two\n  private def again = 2\n  def go = again\nend\n",
              "a.rb" => "class A\n  class X; end\n  private_constant :X\n  # declscope:shared(two)\n  private def work = 1\n  # declscope:shared(descendants)\n  Y = 1\nend\n", "b.rb" => "class B < A\n  def x = X\n  def go = work\n  def y = Y\nend\n",
              "c.rb" => "class A\n  private_constant :Y\nend\n" }
    query(files) do |q|
      line = ->(path, line, key) { q.uses_at(path, line).map { |use, site| q.explain_text(q.explain_use(use, site))[/#{key}: (.*)/, 1] } }
      assert_equal ["add # declscope:shared(b) to the private_constant, or move X to b.rb"], line.call("b.rb", 2, "resolve")
      assert_equal ["replace # declscope:shared(two) with # declscope:shared(descendants)"], line.call("b.rb", 3, "resolve")
      assert_equal ["admitted by shared(descendants)"], line.call("b.rb", 4, "verdict")
      assert_equal ["admitted by the definition in one.rb", "admitted by private"], line.call("one.rb", 3, "verdict") + line.call("two.rb", 3, "verdict")
    end
  end

  def test_the_private_declarations_that_files_share
    query do |q|
      assert_equal <<~TEXT, %w[base.rb child.rb again.rb].map { |path| q.contract_text(q.contract(path)) }.join
        base.rb (namespace base)
        private declarations in this file
          Base::LIMIT  private, used from child, crossing
          Base#work    shared(child), used from child
          Base#rest    private, used from (core), child, deep, mixin, crossing
        private declarations of other files used here
          (none)
        child.rb (namespace child)
        private declarations in this file
          (none)
        private declarations of other files used here
          Base#rest    base.rb, private, crossing
          Base#work    base.rb, shared(child)
          Base::LIMIT  base.rb, private, crossing
        again.rb (namespace again)
        private declarations in this file
          Alone#own  private
          Alone#one  private
          Alone#two  private
        private declarations of other files used here
          (none)
      TEXT
      assert_equal "no.rb is not a source of this project", assert_raises(ArgumentError) { q.contract("no.rb") }.message
    end
  end

  def test_a_namespace_of_another_directory
    query("a.rb" => "class A\n  private def work = 1\nend\n", "sub/a.rb" => "class A\n  def go = work\nend\n", "sub/b.rb" => "class A\n  def on = work\nend\n") do |q|
      assert_equal ["b", "sub/a"], q.contract("a.rb")[:declarations].first[:usedBy]
    end
  end

  def test_a_class_of_ruby_that_inherits_from_another
    query("io.rb" => "class IO\n  private def work = 1\nend\n", "file.rb" => "class File\n  def go = work\nend\n") do |q|
      assert_equal ["file"], q.contract("io.rb")[:declarations].first[:usedBy]
    end
  end

  def test_a_map_of_the_files_around_a_module
    query do |q|
      assert_equal <<~TEXT.chomp, q.map("Base")
        flowchart LR
          f0["base.rb"]
          f1["child.rb"]
          f2["core.rb"]
          f3["deep.rb"]
          f1 -- "LIMIT, rest, work: descendants" --> f0
          f2 -- "rest: shared" --> f0
          f3 -- "rest: descendants" --> f0
      TEXT
      assert_equal "flowchart LR\n  f0[\"host.rb\"]\n  f1[\"mixin.rb\"]", q.map("Mixin")
      assert_equal "flowchart LR\n  f0[\"again.rb\"]", q.map("Alone")
      assert_equal "unknown module Nope", assert_raises(ArgumentError) { q.map("Nope") }.message
    end
  end

  def test_a_map_escapes_what_mermaid_reads_in_a_label
    query("a\"#1.rb" => "class A\n  private def `(command) = command\nend\n", "b.rb" => "class B < A\n  def go = `ls`\n  def run = send(:`, 1)\nend\n") do |q|
      assert_equal "flowchart LR\n  f0[\"a#34;#35;1.rb\"]\n  f1[\"b.rb\"]\n  f1 -- \"#96;: descendants\" --> f0", q.map("A")
    end
  end

  def test_whether_a_file_may_use_a_declaration
    files = FILES.merge("low.rb" => "class Low; end\nclass High < Base; end\n", "wide.rb" => "class Wide\n  # declscope:shared(descendants)\n  private def own = 1\nend\n",
                        "sub.rb" => "class Other; end\nclass Sub < Wide; end\n",
                        "mid.rb" => "class Mid < Top\n  # declscope:shared(ancestors)\n  private def up = 1\n  private def own = 1\nend\n",
                        "both.rb" => "class Leaf < Mid; end\nclass Top; end\n", "top.rb" => "class Alien; end\nclass Top; end\n")
    query(files) do |q|
      can = ->(name, path) { q.can_use(q.named(name), path).values_at(:allowed, :relation, :directive) }
      { "child.rb" => "descendants", "low.rb" => "descendants", "plain.rb" => nil, "core.rb" => nil, "a_spec.rb" => "test" }.each do |path, relation|
        assert_equal [false, relation, "# declscope:shared"], can.call("Base#rest", path), path
      end
      assert_equal [true, "descendants", nil], can.call("Wide#own", "sub.rb")
      assert_equal [false, nil, "# declscope:shared(low)"], can.call("Wide#own", "low.rb")
      assert_equal [true, nil, nil], can.call("Base#rest", "base.rb")
      # Of the classes in a file, one that may use it counts most, then one that is related.
      assert_equal [true, "ancestors", nil], can.call("Mid#up", "both.rb")
      assert_equal "ancestors", can.call("Mid#own", "top.rb")[1]
      assert_equal "no.rb is not a source of this project", assert_raises(ArgumentError) { can.call("Base#rest", "no.rb") }.message
    end
  end

  def test_names_of_declarations
    query do |q|
      { "Base#wrok" => ". Did you mean Base#work?", "Nope#work" => ". Did you mean Base#work?", "x" => ": give PATH:LINE[:COLUMN] or a name such as User#token" }.each do |name, hint|
        assert_equal "no declaration #{name}#{hint}", assert_raises(ArgumentError) { q.named(name) }.message
      end
    end
  end

  def test_what_is_at_a_place
    query do |q|
      keys = ->(sites) { sites.map(&:key) }
      assert_equal %w[Alone#one Alone#two], keys.call(q.subjects_at("again.rb", 3))
      assert_equal %w[Alone#two], keys.call(q.subjects_at("again.rb", 3, 22))
      assert_equal %w[Child#go Base#rest Base#work], keys.call(q.subjects_at("child.rb", 2)).sort.reverse.sort_by { |key| key[/#.*/] }
      at = ->(*place) { q.subject_at(*place)&.key }
      # The name with the place just after it, else what the line declares, else what it uses.
      assert_equal %w[Child#go Child#go Child#go Child#go Base#work Base#work Base#rest], [nil, 6, 7, 9, 13, 17, 19].map { |column| at.call("child.rb", 2, column) }
      assert_equal ["Base#work", nil, nil], [at.call("child.rb", 3), at.call("child.rb", 9), at.call("no.rb", 1)]
      declared = ->(*place) { q.declaration_at(*place)&.decl&.name }
      assert_equal %w[one one two two one], [nil, 16, 22, 24, 1].map { |column| declared.call("again.rb", 3, column) }
      assert_nil declared.call("again.rb", 4)
    end
  end
end
