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

  # The cells of each table below its heading, without the row that names the columns.
  def tables(text)
    text.split(/^(?:## |<summary>)/).drop(1).to_h do |part|
      heading, *lines = part.lines(chomp: true)
      [heading, lines.grep(/^\|(?! -)/).drop(1).map { |line| line[1..-2].split("|").map(&:strip) }]
    end
  end

  def test_the_numbers_in_the_tables
    with_project do |project|
      analysis = Declscope::Analysis.new(project)
      survey = tables(Declscope::Measure.new(analysis, project.sources).survey("markdown"))
      assert_equal [["config", "`.declscope.yaml`", "2"], ["rules", "boundary on, qualify ondemand, fix, surplus strict, unused strict", "2"],
                    ["baseline", "`.declscope-baseline.yaml`, 1 entry", ""], ["parse", "2 packages ok", ""]], survey["Checks in force"]
      assert_equal [%w[`boundary` 1 0 1 0], %w[`qualify` 2 1 0 1], %w[`surplus` 1 0 0 1], %w[`unused` 0 0 - 0]], survey["Findings"].first(4)
      assert_equal [["`app`", "0", "1", "1", "user → auth (1 declaration)"]], survey["Packages — boundary"]
      assert_equal [["`app`", "1", "0", "1", "auth 1 of 2"]], survey["Packages — qualify"]

      text = Declscope::Measure.new(analysis, project.sources.select { |f| File.dirname(f.path) == "app" }).inspect_package("markdown")
      package = tables(text)
      assert_equal [["user → auth", "yes", "0", "0", "1", "0", "1", "1 of 3", "2"], [".:user → auth", "", "0", "1", "0", "0", "0", "1 of 3", "1"],
                    ["auth → user", "yes", "1", "0", "0", "0", "1", "1 of 2", "1"]], package["Table of crossings (3)</summary>"]
      assert_equal [["`Account#auth_token`", "auth", "1 namespace", "baselined"], ["`Account#save`", "auth", "1 namespace", "declared(test)"],
                    ["`Account#id`", "user", "1 namespace", "declared"]], package["Most-reached declarations except `(core)`"]
      assert_equal [["auth", "0", "0", "1", "1 of 2"], ["user", "1", "0", "0", "0 of 1"]], package["Qualify"]
      assert_equal [["auth", "`auth.rb`", "3", "2"], ["user", "`user.rb`", "2", "1"]], package["Namespaces"]
      names = text.scan(/^  (n\d)\["(.*)"\]$/).to_h
      assert_equal [%w[user --> auth], %w[.:user -.-> auth], %w[auth -.-> user]], text.scan(/^  (n\d) (\S+)\|1\| (n\d)$/).map { |from, arrow, to| [names[from], arrow, names[to]] }
    end
  end

  def test_the_diagram_draws_only_the_largest_crossings
    Dir.mktmpdir do |dir|
      names = (1..31).map { |i| "m#{i}" }
      few = names.first(30)
      measured({ "a.rb" => "class A\n#{few.map { |name| "  private def #{name} = 1\n" }.join}end\n" }.merge(few.to_h { |name| ["#{name}.rb", "class A\n  def go = #{name}\nend\n"] })) do |measure|
        assert_equal [30, false], measure.inspect_package("markdown").then { |text| [text.scan("==>").size, text.include?("The diagram shows")] }
      end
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

  def test_survey_points_out_macros_that_take_names_of_methods
    code = <<~CODE
      class Work
        within { step :one }
        step :two, :three
        model :two, :other
        few :one, :two
        open :go, :run, :stop
        known :used, :used, :used
        expose :ONE, :ONE, :ONE
        option :one, :two, :three, :four, :five, :six
        before_save :never
        def self.go = later(:one, :two, :three)
        def go = 1
        def run = 1
        def stop = 1
        ONE = 1
        private_constant :ONE
        def one = 1
        private :one
        private_class_method :one, :two, :three
        obj.later(:one, :two, :three)
        private
        def two = 1
        def three = used
        def used = 1
      end
    CODE
    Dir.mktmpdir do |dir|
      survey = lambda do |config = "{}"|
        { "Gemfile" => "", "work.rb" => code, "work_test.rb" => code.gsub("step", "tested").sub("Work", "WorkTest"), ".declscope.yaml" => config }.each { |path, text| File.write(File.join(dir, path), text) }
        project = Declscope::Project.new(root: dir)
        Declscope::Measure.new(Declscope::Analysis.new(project), project.sources)
      end
      assert_equal [{ "macro" => "step", "methods" => 3 }], JSON.parse(survey.call.survey("json")).dig("macros", "callbacks")
      assert_equal [["`step`", "3"]], tables(survey.call.survey("markdown"))["Macros that seem to take names of private methods"]
      listed = survey.call("uses: {callbacks: [step]}")
      assert_empty JSON.parse(listed.survey("json")).dig("macros", "callbacks")
      refute_includes listed.survey("markdown"), "Macros"
    end
  end

  def test_survey_points_out_macros_that_run_blocks_on_an_instance
    code = <<~CODE
      class Entity
        shown { one }
        shown if: -> { two + two }
        included { shown { outer { shown { three } } } }
        few { one + two }
        inner { included { one + two + three } }
        other.each { one + two + three }
        later { [inner { one }, one, two, three] }
        open { go + run + stop }
        built { from_a + from_b + from_c }
        def go = 1
        def run = 1
        def stop = 1
        private
        def one = 1
        def two = 1
        def three = 1
        def self.from_a = 1
        def self.from_b = 1
        def self.from_c = 1
        private_class_method :from_a, :from_b, :from_c
      end
    CODE
    top = "def four = 1\ndef five = 1\ndef six = 1\ntask { four + five + six }\n"
    Dir.mktmpdir do |dir|
      survey = lambda do |config = "{}"|
        { "Gemfile" => "", "entity.rb" => code, "top.rb" => top, ".declscope.yaml" => config }.each { |path, text| File.write(File.join(dir, path), text) }
        project = Declscope::Project.new(root: dir)
        JSON.parse(Declscope::Measure.new(Declscope::Analysis.new(project), project.sources).survey("json")).dig("macros", "blocks")
      end
      assert_equal [%w[later 3], %w[shown 3]], survey.call.map { |row| row.values.map(&:to_s) }
      assert_empty survey.call("uses: {blocks: [shown]}")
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

  PACKAGES = {
    ".declscope.yaml" => "rules: {naming: {qualify: always, public: true, fix: true}}\n",
    "app/a.rb" => "class A\n  # declscope:shared(descendants)\n  private def one = 1\n  # declscope:ignore boundary\n  private def two = 2\n" \
                  "  private def three = three\n  def four = 4\nend\n",
    "app/b.rb" => "class B < A\n  def go = one + two\n  def on = three\nend\n",
    "app/c.rb" => "class A\n  def low = three + two\nend\nclass C < A; def a = one; end\n",
    "app/core.rb" => "# declscope:core\n\nclass A\n  private def base = 1\n  def all = base\nend\n",
    "app/d.rb" => "class A; def dd = base; end\n",
    "all/x.rb" => "# declscope:core\n\nclass X; end\n",
    "bad/x.rb" => "class (\n",
    "low/.declscope.yaml" => "rules: {boundary: off, surplus: off, unused: off, naming: {qualify: never}}\n",
    "low/p.rb" => "class P\n  private def lone = 1\nend\n",
    "low/q.rb" => "class P\n  def go = lone\nend\n",
    "a|b/z.rb" => "class Z\n  private def zed = 1\nend\n",
    "a|b/y.rb" => "class Z\n  def go = zed\nend\n"
  }.freeze

  def measured(files = PACKAGES, only: nil, packages: [])
    Dir.mktmpdir do |dir|
      files.each do |path, text|
        FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
        File.write(File.join(dir, path), text)
      end
      project = Declscope::Project.new(root: dir, allow_errors: :package)
      sources = only ? project.sources.select { |file| File.dirname(file.path) == only } : project.sources
      yield Declscope::Measure.new(Declscope::Analysis.new(project), sources, packages:)
    end
  end

  def test_the_whole_survey
    measured(packages: %w[bad low]) do |measure|
      assert_equal <<~TEXT.chomp, measure.survey("markdown")
        ## Checks in force

        | check  | value                                                                   | packages |
        | ------ | ----------------------------------------------------------------------- | -------- |
        | config | `.declscope.yaml`                                                       | 3        |
        | rules  | boundary on, qualify always, public, fix, surplus strict, unused strict | 3        |
        | config | `.declscope.yaml` → `low/.declscope.yaml`                               | 1        |
        | rules  | boundary off, qualify never, public, fix, surplus off, unused off       | 1        |
        | parse  | 4 packages ok                                                           |          |

        ## Failed packages

        - bad

        ## Findings

        | rule        | found | ignored | baselined | reported |
        | ----------- | ----- | ------- | --------- | -------- |
        | `boundary`  | 4     | 1       | 0         | 3        |
        | `qualify`   | 3     | 0       | 0         | 3        |
        | `surplus`   | 0     | 0       | 0         | 0        |
        | `unused`    | 0     | 0       | -         | 0        |
        | `directive` | 0     | 0       | -         | 0        |
        | `filter`    | 0     | 0       | -         | 0        |

        ## What the boundary findings need

        | scope                                 | reported |
        | ------------------------------------- | -------- |
        | other files                           | 2        |
        | `shared(descendants)` and other files | 1        |

        ## Packages — boundary

        | package | reported | baselined | declared | largest crossing       |
        | ------- | -------- | --------- | -------- | ---------------------- |
        | `app`   | 2        | 0         | 1        | b → a (3 declarations) |
        | `a\\|b`  | 1        | 0         | 0        | y → z (1 declaration)  |
        | `low`   | -        | -         | -        | q → p (1 declaration)  |

        1 package with nothing to show.

        ## Packages — qualify

        | package | reported | baselined | exempt | worst namespace |
        | ------- | -------- | --------- | ------ | --------------- |
        | `app`   | 1        | 0         | 0      | c 1 of 2        |
        | `a\\|b`  | 2        | 0         | 0      | y 2 of 2        |

        2 packages with nothing to show.
      TEXT
      data = JSON.parse(measure.survey("json"), symbolize_names: true)
      on = { boundary: true, qualify: "always", exported: true, fix: true, surplus: "strict", unused: "strict" }
      off = { boundary: false, qualify: "never", exported: true, fix: true, surplus: "off", unused: "off" }
      assert_equal({ typeCheck: { packages: 4, failed: ["bad"] }, baselines: [],
                     configs: [{ chain: [".declscope.yaml"], packages: 3, rules: on },
                               { chain: [".declscope.yaml", "low/.declscope.yaml"], packages: 1, rules: off }] }, data[:checks])
      assert_equal %i[boundary qualify surplus], data[:totals].select { |_, row| row[:keyable] }.keys
      assert_equal [true], data[:totals].values.map { |row| row[:asked] }.uniq
      assert_equal [["app", 5, 1, false], ["a|b", 2, 0, false], ["all", 1, 1, true], ["low", 2, 0, false]],
                   data[:packages].map { |row| row.values_at(:package, :namespaces, :coreFiles, :allCore) }
      assert_equal({ package: "low", namespaces: 2, coreFiles: 0, allCore: false, boundary: { asked: false, reported: 0, baselined: 0, declared: 0 },
                     qualify: { asked: false, reported: 0, baselined: 0, exempt: 0 }, largest: { from: "q", to: "p", reached: 1, uses: 1 } }, data[:packages].last)
    end
  end

  def test_the_whole_inspection
    measured(only: "app") do |measure|
      assert_equal <<~TEXT.chomp, measure.inspect_package("markdown")
        # app

        Config files: `.declscope.yaml`

        ## Crossings

        ```mermaid
        graph LR
          n0["b"]
          n1["a"]
          n2["c"]
          n3["d"]
          n4["(core)"]
          n0 ==>|3| n1
          n2 ==>|3| n1
          n3 ==>|1| n4
        ```

        <details>
        <summary>Table of crossings (3)</summary>

        | crossing   | mutual | declared | declared(test) | baselined | reported | clears | reached | uses |
        | ---------- | ------ | -------- | -------------- | --------- | -------- | ------ | ------- | ---- |
        | b → a      |        | 1        | 0              | 0         | 1        | 0      | 3 of 5  | 3    |
        | c → a      |        | 1        | 0              | 0         | 1        | 0      | 3 of 5  | 3    |
        | d → (core) |        | 0        | 0              | 0         | 1        | 1      | 1 of 2  | 1    |

        </details>

        Left out: 2 edges that the default scopes admit.

        ## Most-reached declarations except `(core)`

        | declaration | namespace | reached from | state    |
        | ----------- | --------- | ------------ | -------- |
        | `A#one`     | a         | 2 namespaces | declared |
        | `A#three`   | a         | 2 namespaces | reported |
        | `A#two`     | a         | 2 namespaces | ignored  |

        ## Qualify

        | namespace | exempt | baselined | reported | saturation |
        | --------- | ------ | --------- | -------- | ---------- |
        | (core)    | -      | -         | -        | -          |
        | a         | 0      | 0         | 0        | 0 of 1     |
        | b         | 0      | 0         | 0        | 0 of 1     |
        | c         | 0      | 0         | 1        | 1 of 2     |
        | d         | 0      | 0         | 0        | 0 of 1     |

        ## Namespaces

        | namespace | files     | declarations | qualify targets |
        | --------- | --------- | ------------ | --------------- |
        | (core)    | `core.rb` | 2            | -               |
        | a         | `a.rb`    | 5            | 1               |
        | b         | `b.rb`    | 3            | 1               |
        | c         | `c.rb`    | 3            | 2               |
        | d         | `d.rb`    | 1            | 1               |
      TEXT
      data = JSON.parse(measure.inspect_package("json"), symbolize_names: true)
      assert_equal %w[A/open/constant A#one/declared/method A#three/reported/method A#two/ignored/method],
                   data[:edges].select { |edge| edge[:from] == "b" }.map { |edge| edge.values_at(:declaration, :state, :kind).join("/") }
      assert_equal [{ namespace: "c", file: "c.rb", declaration: "A#low", kind: "method", exported: true, state: "reported", fixable: false }], data[:names]
      assert_equal [[1, 0], [1, 0], [0, 0]], data[:crossings].map { |row| row.values_at(:ignored, :unchecked) }
    end
  end

  def test_an_inspection_without_checks_or_crossings
    measured(only: "low") do |measure|
      text = measure.inspect_package("markdown")
      assert_includes text, "# low\n\nConfig files: `.declscope.yaml` → `low/.declscope.yaml`\n\n## Crossings\n"
      assert_includes text, "  n0 -.->|1| n1\n"
      tables = tables(text)
      assert_equal [["q → p", "", "-", "-", "-", "-", "-", "1 of 2", "1"]], tables["Table of crossings (1)</summary>"]
      assert_equal [["`P#lone`", "p", "1 namespace", "unchecked"]], tables["Most-reached declarations except `(core)`"]
      data = JSON.parse(measure.inspect_package("json"))
      assert_equal %w[directive filter], data["findings"].select { |_, row| row["asked"] }.keys
    end
    measured(only: "all") do |measure|
      assert_includes measure.inspect_package("markdown"), "> Every file is in the core namespace.\n\n## Crossings\n\nNothing crosses a namespace in this package.\n"
    end
    measured({ "a.rb" => "class A; end\n", "b.rb" => "class B < A; end\n" }) do |measure|
      text = measure.inspect_package("markdown")
      assert_includes text, "# .\n\n## Crossings\n\nThe default scopes admit every crossing."
      refute_match(/nothing to show/, text)
      assert_match(/^\| config \| defaults /, measure.survey("markdown"))
    end
    measured { |measure| assert_equal "inspect requires one package", assert_raises(ArgumentError) { measure.inspect_package("json") }.message }
  end

  def test_a_package_without_files
    files = { ".declscope.yaml" => "filter: {only: [a.rb]}\n", "app/a.rb" => "class A; end\n" }
    %w[none other others].each { |dir| files.merge!("#{dir}/.declscope.yaml" => "filter: {only: ['*.rb']}\n", "#{dir}/x.rb" => "class X; end\n") }
    measured(files, packages: ["none"], only: "none") do |measure|
      assert_equal <<~TEXT.chomp, measure.inspect_package("markdown")
        # none

        Config files: `.declscope.yaml` → `none/.declscope.yaml`

        > No files were analyzed in this package.

        ## Crossings

        Nothing crosses a namespace in this package.

        ## Namespaces

        | namespace | files | declarations |
        | --------- | ----- | ------------ |
      TEXT
      data = JSON.parse(measure.inspect_package("json"))
      assert_equal [false, 1], [data["allCore"], data.dig("findings", "filter", "found")]
      assert_equal [], data.values_at("namespaces", "crossings", "edges", "names").flatten
      assert_equal [{ "package" => "none", "namespaces" => 0, "coreFiles" => 0, "allCore" => false }],
                   JSON.parse(measure.survey("json"))["packages"].map { |row| row.except("boundary", "qualify") }
    end
  end

  def test_no_more_than_the_first_directories_of_tests
    { 3 => "`t0/test` (1), `t1/test` (1), `t2/test` (1). If", 4 => "`t0/test` (1), `t1/test` (1), `t2/test` (1), 1 more. If" }.each do |count, expected|
      files = (0...count).to_h { |i| ["t#{i}/test/m.rb", "module M#{i}\n  private def help = 1\nend\n"] }
      count.times { |i| files["use#{i}.rb"] = "class U#{i}\n  include M#{i}\n  def go = help\nend\n" }
      measured(files) { |measure| assert_includes measure.survey("markdown"), expected }
    end
  end

  def test_what_has_nothing_to_name
    files = { ".declscope.yaml" => "rules: {naming: {qualify: always}}\n", "a.rb" => "# declscope:core\n\nclass A\n  private def base = 1\nend\n",
              "b.rb" => "class A\n  private def b_own = base\n  def go = b_own\nend\n" }
    measured(files) do |measure|
      text = measure.inspect_package("markdown")
      assert_includes text, "Table of crossings (1)"
      refute_includes text, "Most-reached"
      assert_equal [["(core)", "-", "-", "-", "-"], ["b", "0", "0", "0", "0 of 1"]], tables(text)["Qualify"]
      assert_match(/## Packages — qualify\n\n1 package with nothing to show\.\z/, measure.survey("markdown"))
    end
  end

  def test_what_is_settled_by_ancestors_and_by_another_namespace
    measured({ "a.rb" => "class A\n  def go = below\nend\n", "b.rb" => "class B < A\n  private def below = 1\nend\n" }) do |measure|
      assert_equal [{ "relations" => ["ancestors"], "files" => false, "reported" => 1 }], JSON.parse(measure.survey("json"))["needs"]
      assert_includes measure.survey("markdown"), "| `shared(ancestors)` | 1        |"
    end
  end

  def test_the_order_of_crossings_and_declarations
    names = (1..11).map { |i| format("m%02d", i) }
    files = { "a.rb" => "class A\n#{names.map { |name| "  private def #{name} = 1\n" }.join}end\n",
              "p.rb" => "class A\n  def p = [m01, m01, m02]\nend\n", "q.rb" => "class A\n  def q = [m02, m03, m04]\nend\n",
              "r.rb" => "class A\n  def r = [#{names.join(", ")}]\nend\n", "s.rb" => "class A\n  def s = [m02, m03]\nend\n" }
    measured(files) do |measure|
      tables = tables(measure.inspect_package("markdown"))
      assert_equal ["r → a", "q → a", "p → a", "s → a"], tables["Table of crossings (4)</summary>"].map(&:first)
      assert_equal %w[m02 m03 m01 m04 m05 m06 m07 m08 m09 m10], tables["Most-reached declarations except `(core)`"].map { |row| row.first[/m\d+/] }
      assert_equal "7", tables["Table of crossings (4)</summary>"].first[6]
    end
  end
end
