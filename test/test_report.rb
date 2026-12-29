# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "declscope"
require "declscope/report"

class ReportTest < Minitest::Test
  FILES = {
    "a.rb" => "class A\n  X = \"日本\"; private def work = 1\n  # declscope:shared\n  private def rest = 1\nend\n",
    "b, c.rb" => "class B < A\n  def go = [\"日\", work,\n            work]\n  def on = work\nend\n"
  }.freeze

  def render(format, **options)
    Dir.mktmpdir do |root|
      FILES.each { |path, text| File.write(File.join(root, path), text) }
      findings = Declscope::Analysis.new(Declscope::Project.new(root:)).tap(&:verify).diagnostics
      findings = yield findings if block_given?
      Declscope::Report.render(format, findings, **options)
    end
  end

  WORK = 'method A#work is private to namespace "a", but is used from namespace "b_c" (needs shared(descendants))'
  REST = "surplus # declscope:shared: narrower scope is sufficient"
  USED = 'used here, in namespace "b_c"'
  PRINTS = %w[737dd6111504cc29a17670450c83d79a 02bb52faea3a3bae6e3e1b604057471c].freeze

  def test_text_counts_bytes_and_joins_the_uses_of_a_file
    assert_equal <<~TEXT.chomp, render("text")
      a.rb:2:29: #{WORK}
      b, c.rb:2:20: \t#{USED}, also at lines 3, 4
      a.rb:3:3: #{REST}
    TEXT
    assert_equal <<~TEXT.chomp, render("text") { |all| all.map { |d| Declscope::Report.below("x", d) } }
      x/a.rb:2:29: #{WORK}
      x/b, c.rb:2:20: \t#{USED}, also at lines 3, 4
      x/a.rb:3:3: #{REST}
    TEXT
    assert_equal <<~TEXT.chomp, render("text") { |all| all.map { |d| Declscope::Report.in_characters(d) { |path| FILES[path].lines } } }
      a.rb:2:25: #{WORK}
      b, c.rb:2:18: \t#{USED}, also at lines 3, 4
      a.rb:3:3: #{REST}
    TEXT
  end

  def test_json
    related = [[2, 20], [3, 13], [4, 12]].map { |line, column| { "path" => "b, c.rb", "line" => line, "column" => column, "evidence" => ["static"], "message" => USED } }
    assert_equal({ "version" => 1, "findings" => [
                   { "path" => "a.rb", "line" => 2, "column" => 29, "rule" => "boundary", "message" => WORK, "related" => related, "fix" => true,
                     "declaration" => "method A#work", "scope" => "private", "needs" => "shared(descendants)", "evidence" => ["static"] },
                   { "path" => "a.rb", "line" => 3, "column" => 3, "rule" => "surplus", "message" => REST, "related" => [], "fix" => false,
                     "declaration" => "method A#rest", "scope" => "shared", "needs" => "private", "evidence" => ["static"] }
                 ] }, JSON.parse(render("json")))
  end

  def test_github
    assert_equal <<~TEXT.chomp, render("github")
      ::error file=a.rb,line=2,col=29,title=boundary::#{WORK}
      ::error file=a.rb,line=3,col=3,title=surplus::#{REST}
    TEXT
  end

  def test_sarif
    place = ->(uri, line, column) { { "artifactLocation" => { "uri" => uri }, "region" => { "startLine" => line, "startColumn" => column } } }
    result = lambda do |rule, message, line, column, related, print|
      { "ruleId" => rule, "level" => "error", "message" => { "text" => message }, "locations" => [{ "physicalLocation" => place.call("a.rb", line, column) }],
        "relatedLocations" => related, "partialFingerprints" => { "declscope" => print } }
    end
    related = [[2, 20], [3, 13], [4, 12]].each_with_index.map do |(line, column), id|
      { "id" => id, "message" => { "text" => USED }, "physicalLocation" => place.call("b%2C%20c.rb", line, column) }
    end
    report = JSON.parse(render("sarif"))
    run = report["runs"].first
    assert_equal ["2.1.0", 1, "unicodeCodePoints"], [report["version"], report["runs"].size, run["columnKind"]]
    assert_equal ["declscope", Declscope::VERSION, %w[boundary surplus]],
                 [*run["tool"]["driver"].values_at("name", "version"), run["tool"]["driver"]["rules"].map { |rule| rule["id"] }]
    assert_equal ["A declaration is used from a namespace its scope does not admit", "A scope is wider than its uses need"],
                 run["tool"]["driver"]["rules"].map { |rule| rule["shortDescription"]["text"] }
    assert_equal [result.call("boundary", WORK, 2, 29, related, PRINTS.first), result.call("surplus", REST, 3, 3, [], PRINTS.last)], run["results"]
  end

  def test_gitlab
    assert_equal [["boundary", WORK, 2], ["surplus", REST, 3]].zip(PRINTS).map { |(rule, message, line), print|
      { "description" => message, "check_name" => rule, "fingerprint" => print, "severity" => "major", "location" => { "path" => "a.rb", "lines" => { "begin" => line } } }
    }, JSON.parse(render("gitlab"))
  end

  def test_rdjson
    start = { "line" => 2, "column" => 1 }
    assert_equal [
      { "message" => WORK, "severity" => "ERROR", "code" => { "value" => "boundary" },
        "location" => { "path" => "a.rb", "range" => { "start" => { "line" => 2, "column" => 29 } } },
        "suggestions" => [{ "range" => { "start" => start, "end" => start }, "text" => "  # declscope:shared(descendants)\n" }] },
      { "message" => REST, "severity" => "ERROR", "code" => { "value" => "surplus" },
        "location" => { "path" => "a.rb", "range" => { "start" => { "line" => 3, "column" => 3 } } } }
    ], JSON.parse(render("rdjson"))["diagnostics"]
    Dir.mktmpdir do |root|
      File.write(File.join(root, "a.rb"), "class A; private def work = 1; end\n")
      File.write(File.join(root, "b.rb"), "class B < A; def go = work; end\n")
      found = Declscope::Analysis.new(Declscope::Project.new(root:)).tap(&:verify).diagnostics
      start = JSON.parse(Declscope::Report.render("rdjson", found)).dig("diagnostics", 0, "suggestions", 0, "range", "start")
      assert_equal({ "line" => 1, "column" => 1 }, start)
    end
  end

  def test_rdjson_suggests_a_fix_of_one_file_only
    suggested = lambda do |*places|
      code = render("rdjson") do |findings|
        files = findings.first.subject.file.then { |file| { "a.rb" => file, "b, c.rb" => file.dup.tap { |copy| copy.define_singleton_method(:path) { "b, c.rb" } } } }
        findings.first.edits = places.map { |path, from, to, text| Declscope::Edit.new(files.fetch(path), from, to, text) }
        findings.first(1)
      end
      JSON.parse(code).dig("diagnostics", 0, "suggestions")&.map { |s| [*s["range"].values.flat_map(&:values), s["text"]] }
    end
    # Parts that touch are one suggestion, whatever their order.
    assert_equal [[1, 1, 3, 1, "xy"], [4, 1, 4, 3, "z"]], suggested.(["a.rb", 8, 45, "y"], ["a.rb", 66, 68, "z"], ["a.rb", 0, 8, "x"], ["a.rb", 0, 8, "x"])
    assert_nil suggested.(["a.rb", 0, 8, "x"], ["b, c.rb", 0, 8, "x"])
  end
end
