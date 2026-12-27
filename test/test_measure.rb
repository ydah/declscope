# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "declscope"
require_relative "../lib/declscope/measure"

class MeasureTest < Minitest::Test
  def with_project
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, ".declscope.yaml"), "rules: {naming: {qualify: ondemand, fix: true}}")
      File.write(File.join(dir, ".declscope-baseline.yaml"), <<~YAML)
        packages:
          app:
            boundary:
              auth: ["Account#auth_token"]
      YAML
      FileUtils.mkdir_p(File.join(dir, "app"))
      File.write(File.join(dir, "app/auth.rb"), <<~CODE)
        class Account
          private
          def auth_token = id
          # declscope:shared(test)
          def save = 42
        end
      CODE
      File.write(File.join(dir, "app/user.rb"), <<~CODE)
        class Account
          def call = [auth_token, auth_token]
          private
          # declscope:shared
          # declscope:ignore qualify
          def id = 1
        end
      CODE
      File.write(File.join(dir, "test_user.rb"), "class Account; def check = save; end")
      yield Declscope::Project.new(root: dir)
    end
  end

  def test_inspect_counts_edges_and_preserves_distinct_namespace_identities
    with_project do |project|
      files = project.sources.select { |f| File.dirname(f.path) == "app" }
      report = Declscope::Measure.new(Declscope::Analysis.new(project), files)
      data = JSON.parse(report.inspect_package("json"))
      assert_equal [".declscope.yaml"], data["config"]
      assert_equal 2, data["namespaces"].size
      assert_equal 3, data["crossings"].size
      assert_equal 1, data["crossings"].first["baselined"]
      assert_equal 1, data["crossings"].first["clears"]
      assert_equal 2, data["crossings"].count { |c| c["mutual"] }
      assert_includes data["edges"].map { |edge| edge["from"] }, ".:user"
      assert_equal "declared(test)", data["edges"].find { |e| e["declaration"] == "Account#save" }["state"]
      assert_equal %w[reported exempt], data["names"].map { |name| name["state"] }
      assert data["names"].first["fixable"]
      text = report.inspect_package("markdown")
      assert_includes text, "graph LR"
      assert_equal ["Crossings", "Most-reached declarations except `(core)`", "Qualify", "Namespaces"], text.scan(/^## (.+)/).flatten
      File.write(File.join(project.root, ".declscope.yaml"), "rules: {naming: {qualify: never}}\n")
      off = Declscope::Project.new(root: project.root)
      refute_match(/qualify/i, Declscope::Measure.new(Declscope::Analysis.new(off), off.sources.select { |f| File.dirname(f.path) == "app" }).inspect_package("markdown"))
    end
  end

  def test_the_diagram_draws_only_the_largest_crossings
    Dir.mktmpdir do |dir|
      names = (1..31).map { |i| "m#{i}" }
      File.write(File.join(dir, "a.rb"), "class A\n#{names.map { |name| "  private def #{name} = 1\n" }.join}  private def more = 1\nend\n")
      names.each { |name| File.write(File.join(dir, "#{name}.rb"), "class A\n  def use_#{name} = #{name}#{' + more' if name == 'm31'}\nend\n") }
      project = Declscope::Project.new(root: dir)
      text = Declscope::Measure.new(Declscope::Analysis.new(project), project.sources).inspect_package("markdown")
      assert_equal 30, text.scan("==>").size
      assert_includes text, "==>|2|"
      assert_includes text, "The diagram shows the 30 largest of 31 crossings."
      assert_includes text, "Table of crossings (31)"
    end
  end

  def test_survey_points_out_helpers_of_tests
    Dir.mktmpdir do |dir|
      files = { "lib/test/a.rb" => 1, "test/support/b.rb" => 2, "core/spec/c.rb" => 1, "x/tests/d.rb" => 1, "y/test/e.rb" => 1 }
      files.each_with_index do |(path, size), i|
        FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
        names = Array.new(size) { |n| "help#{n}" }
        File.write(File.join(dir, path), "module M#{i}\n#{names.map { |name| "  private def #{name} = 1\n" }.join}end\n")
        File.write(File.join(dir, "use#{i}.rb"), "class U#{i}\n  include M#{i}\n  def go = [#{names.join(", ")}]\nend\n")
      end
      project = Declscope::Project.new(root: dir)
      report = Declscope::Measure.new(Declscope::Analysis.new(project), project.sources)
      assert_equal [["test", 2], ["core/spec", 1], ["x/tests", 1], ["y/test", 1]], JSON.parse(report.survey("json"))["tests"].map(&:values)
      assert_includes report.survey("markdown"), "Declared in directories of tests: `test` (2), `core/spec` (1), `x/tests` (1), 1 more. If"
    end
  end

  def test_survey_counts_what_the_findings_need
    Dir.mktmpdir do |dir|
      { "a.rb" => "class A\n  private def one = 1\n  private def two = 2\n  private def three = 3\nend", "b.rb" => "class B < A\n  def go = one + two\nend",
        "c.rb" => "class A\n  def open = two\nend", "a_test.rb" => "# declscope:namespace t\n\nclass A; def try = three; end" }
        .each { |file, text| File.write(File.join(dir, file), text) }
      project = Declscope::Project.new(root: dir)
      report = Declscope::Measure.new(Declscope::Analysis.new(project), project.sources)
      assert_equal [[%w[descendants], false], [%w[descendants], true], [%w[test], false]],
                   JSON.parse(report.survey("json"))["needs"].map { |need| need.values_at("relations", "files") }.sort_by(&:to_s)
      assert_includes report.survey("markdown"), "| `shared(descendants)` and other files | 1        |"
    end
  end

  def test_survey_folds_by_declaration_and_ranks_packages
    with_project do |project|
      report = Declscope::Measure.new(Declscope::Analysis.new(project), project.sources)
      data = JSON.parse(report.survey("json"))
      assert_equal ["app", "."], data["packages"].map { |p| p["package"] }
      assert_equal 1, data.dig("totals", "boundary", "baselined")
      assert_equal 1, data.dig("packages", 0, "boundary", "declared")
      assert_equal "auth", data.dig("packages", 0, "qualify", "worst", "namespace")
      refute data.dig("packages", 1, "qualify", "asked")
      assert_equal 2, data.dig("checks", "configs", 0, "packages")
      text = report.survey("markdown")
      assert_includes text, "## Checks in force"
      assert_match(/^\| `app` /, text)
      refute_match(/^\| `\.` /, text)
      assert_includes text, "1 package with nothing to show."
    end
  end
end
