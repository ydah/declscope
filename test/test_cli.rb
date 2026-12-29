require "minitest/autorun"
require "open3"
require "tmpdir"
require "json"
require "declscope/workspace"
require "declscope/changes"

class CLITest < Minitest::Test
  parallelize_me!

  EXE = File.expand_path("../exe/declscope", __dir__)

  def cli(status, *args)
    out, err, result = Open3.capture3(RbConfig.ruby, EXE, *args, chdir: @dir)
    assert_equal status, result.exitstatus, "#{out}\n#{err}"
    out + err
  end

  def setup
    @dir = Dir.mktmpdir
    write("a.rb", "class A\n  private def work = 1\nend\n")
    write("b.rb", "class B < A; def run = work; end\n")
  end

  def write(path, code)
    File.write(File.join(@dir, path), code)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_paths_and_outputs
    assert_includes cli(3, "a.rb"), "A#work"
    assert cli(3).end_with?("declscope: 1 finding in 1 file\n")
    refute_includes cli(3, "--format", "json"), "1 finding in"
    assert_empty cli(0, "b.rb")
    assert_includes cli(3, "--format", "github"), "::error file=a.rb"
    assert_includes cli(0, "--fix", "--diff"), "+  # declscope:shared"
    cli(3)
    cli(0, "--fix")
    cli(0)
  end

  def test_text_has_one_line_for_each_file_that_uses_a_declaration
    write("b.rb", "class B < A\n  def run = work + work\n  def go = work\n  def do = work\nend\n")
    write("c.rb", "class C < A\n  def run = work\n  def go = work\nend\n")
    uses = cli(3).lines.grep(/used here/).map { |line| line.delete("\t").chomp }
    assert_equal ['b.rb:2:13: used here, in namespace "b", also at lines 3, 4', 'c.rb:2:13: used here, in namespace "c", also at line 3'], uses
    assert_equal 6, JSON.parse(cli(3, "--format", "json").lines.first)["findings"].first["related"].size
  end

  def test_rename
    before = File.read(File.join(@dir, "a.rb"))
    assert_includes cli(0, "rename", "b.rb:1:28", "task", "--diff"), "+  private def task = 1"
    assert_equal before, File.read(File.join(@dir, "a.rb"))
    assert_equal "Renamed method A#work to task at 2 places in 2 files\n", cli(0, "rename", "a.rb:2", "task")
    assert_equal "class B < A; def run = task; end\n", File.read(File.join(@dir, "b.rb"))
    assert_includes cli(2, "rename", "b.rb:1", "job"), "b.rb:1 has B, run, A, task: add a column"
    assert_includes cli(2, "rename", "a.rb:2", "run"), "B already has run"
    write("c.rb", "class C < Vendor::Base; private def work = 1; def go = work; end\nmodule M; private def lift = 1; def up = lift; end\n")
    assert_includes cli(0, "rename", "c.rb:1:37", "job", "--diff"), "Vendor::Base may also define or use work or job"
    assert_includes cli(0, "rename", "c.rb:2:23", "job", "--diff"), "what includes M may also define or use lift or job"
    write("d.rb", "class D\n  def go = lone\n  private def lone = 1\nend\n")
    assert_equal "Renamed method D#lone to only at 2 places in 1 file\n", cli(0, "rename", "D#lone", "only")
    cli(2, "rename", "a.rb:2")
    cli(2, "rename", "a.rb:9", "job")
  end

  def test_a_file_that_changes_during_the_analysis_is_not_overwritten
    code = <<~CODE
      Declscope::Fix.singleton_class.prepend(Module.new { def changes(...) = super.tap { File.write("a.rb", "# new\n") } })
      exit Declscope::CLI.new.run(["--fix"])
    CODE
    write("0.rb", "class Zero\n  private def nought = 1\nend\nclass One < Zero; end\n")
    write("1.rb", "class Two < Zero; def run = nought; end\n")
    _, err, status = Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-r", "declscope", "-r", "declscope/cli", "-e", code, chdir: @dir)
    assert_equal [1, "declscope: #{File.realpath(@dir)}/a.rb changed during analysis\n"], [status.exitstatus, err]
    assert_equal "# new\n", File.read(File.join(@dir, "a.rb"))
    refute_includes File.read(File.join(@dir, "0.rb")), "declscope:"
  end

  def test_version_and_help
    assert_equal "#{Declscope::VERSION}\n", cli(0, "--version")
    assert_match(/\AUsage: declscope \[COMMAND\] \[options\] \[paths\]\n.*^Options:\n.*--fix/m, cli(0, "--help"))
    ["explain A#work", "doctor", "inspect ."].each { |command| assert_includes cli(2, *command.split, "--format", "sarif"), "invalid argument: --format sarif (want one of #{command.start_with?("inspect") ? "markdown" : "text"}, json)" }
  end

  def test_a_line_with_several_declarations
    write("a.rb", "class A\n  private def one = 1; private def two = 2\n  def run = one + two\nend\n")
    assert_includes cli(2, "rename", "a.rb:2", "three"), "a.rb:2 has one, two: add a column"
    cli(0, "rename", "a.rb:2:36", "three")
    assert_equal "class A\n  private def one = 1; private def three = 2\n  def run = one + three\nend\n", File.read(File.join(@dir, "a.rb"))
  end

  def test_a_forced_rename_lists_what_to_check
    write("c.rb", "it 'shows work in progress'\nx.send(:work)\nrun %i[rest\nwork]\n")
    write("d.erb", "<%= work %>")
    refused = cli(2, "rename", "A#work", "task")
    assert_includes refused, "c.rb:2 may also refer to it in a way that syntax cannot resolve. With --force"
    listed = cli(0, "rename", "A#work", "task", "--force")
    assert_includes listed, "these may also refer to work:\n  c.rb:2\n  c.rb:4\n  d.erb\n"
    assert_includes listed, "Renamed method A#work to task at 2 places in 2 files\n"
    write("e.rb", "class E < A; def go(name) = send(name); end")
    assert_includes cli(2, "rename", "A#task", "job"), "names it computes. With --force"
    assert_includes cli(0, "rename", "A#task", "job", "--force"), "code in A or a related module refers to names it computes"
    assert_includes cli(2, "rename", "A#job", "run", "--force"), "B already has run"
    write("f.rb", "class F\n  def get = @name ||= 1\nend\n")
    write("g.jbuilder", "json.name @name\n")
    write("h.rb", "module Loose\n  def self.included(base) = nil\n  def set = @name = 2\nend\n")
    assert_includes cli(2, "rename", 'F#@name', "@title"), "g.jbuilder:1 may also refer to it"
    listed = cli(0, "rename", 'F#@name', "@title", "--force")
    assert_includes listed, "these may also refer to @name:\n  g.jbuilder:1\n  h.rb:3\n"
    assert_includes listed, 'Renamed ivar F#@name to @title at 1 place in 1 file'
  end

  def test_failure_codes
    cli(2, "--diff")
    cli(2, "--format", "xml")
    assert_includes cli(2, "missing.rb"), "no such command, file or directory: missing.rb"
    assert_includes cli(2, "chek", "a.rb"), "no such command, file or directory: chek\nDid you mean?  check\n"
    assert_includes cli(2, "explain"), "explain expects one argument"
    %w[explain contract map snapshot doctor trace baseline survey].each { |command| assert_includes cli(2, command, "--since", "HEAD"), "invalid option: --since" }
    write("bad.rb", "class (")
    write("worse.rb", "def (")
    out = cli(1, "a.rb")
    assert_match(/^declscope: bad\.rb:1:.*\ndeclscope: worse\.rb:1:.*\ndeclscope: pass --allow-errors/, out)
    refute_includes cli(1, "rename", "A#work", "job"), "--allow-errors"
    File.delete(File.join(@dir, "worse.rb"))
    out = cli(3, "--allow-errors")
    assert_includes out, "left out bad.rb:1"
    assert_includes out, "A#work"
    [%w[contract a.rb], %w[map A], %w[explain A#work], %w[inspect .]].each do |command|
      cli(1, *command)
      out = cli(0, *command, "--allow-errors")
      assert_includes out, "left out bad.rb:1"
      assert_includes out, "work"
    end
    cli(2, "rename", "A#work", "job", "--allow-errors")
  end

  def test_configuration_mistakes_name_their_place
    write(".declscope.yaml", "rules:\n")
    assert_includes cli(2), ".declscope.yaml: rules: expected a mapping with keys boundary"
    write(".declscope.yaml", "packs: {enable: [rial]}")
    assert_match(/packs: unknown pack "rial" .* Did you mean rails\?/, cli(2))
    write(".declscope.yaml", "rules: {boundary: off}\nfilter:\n  omit: []\nrules: {unused: off}\n")
    assert_includes cli(2), ".declscope.yaml: the key rules is on line 1 and again on line 4"
    write(".declscope.yaml", "tests:\n  roots:\n    spec: [app]\n    spec: [lib]\n")
    assert_includes cli(2), "the key spec is on line 3 and again on line 4"
    refute_includes cli(3, "--config", File::NULL), "nothing was checked"
    write(".declscope.yaml", "filter: {only: [nowhere/**]}")
    assert_includes cli(0), "nothing was checked"
  end

  def test_filter_patterns_without_effect_are_named
    FileUtils.mkdir_p(File.join(@dir, "db"))
    write("db/schema.rb", "class Schema; end\n")
    write(".declscope.yaml", "filter: {only: ['*.rb', 'libs/**'], omit: [db, 'coverage/**']}")
    out = cli(3)
    assert_match(/filter.only "libs\/\*\*" stated in .* matches no file$/, out)
    assert_match(/filter.omit "db" stated in .* matches no file. Write db\/ for a directory$/, out)
    refute_includes out, "coverage"
    write(".declscope.yaml", "filter: {only: ['*.rb'], omit: [db/]}")
    refute_includes cli(3), "matches no file"
    Dir.mktmpdir do |outside|
      File.write(config = File.join(outside, "all.yaml"), "filter: {only: ['*.rb', 'app/**']}")
      assert_equal ["app/**"], cli(3, "--config", config).scan(/filter.only "(.*?)"/).flatten
    end
  end

  def test_errors_show_without_warnings
    write("bad.rb", "class (")
    _, err, = Open3.capture3(RbConfig.ruby, "-W0", EXE, chdir: @dir)
    assert_includes err, "declscope: bad.rb:1:"
  end

  def test_ends_quietly_when_its_reader_has_gone
    write("b.rb", "class B < A\n  def run\n#{"    work\n" * 2000}  end\nend\n")
    Open3.popen3(RbConfig.ruby, EXE, "--format", "json", chdir: @dir) do |_, out, err, process|
      out.close
      assert_empty err.read
      assert_equal Signal.list["PIPE"], process.value.termsig
    end
  end

  def test_ends_quietly_on_interrupt
    Open3.popen3(RbConfig.ruby, EXE, "lsp", chdir: @dir) do |input, out, err, process|
      request = JSON.generate(jsonrpc: "2.0", id: 1, method: "initialize", params: { capabilities: {} })
      input.write("Content-Length: #{request.bytesize}\r\n\r\n#{request}")
      out.gets
      Process.kill("INT", process.pid)
      assert_empty err.read
      assert_equal Signal.list["INT"], process.value.termsig
    end
  end

  def test_fix_below_a_byte_order_mark
    write("a.rb", "\uFEFFclass A; private def work = 1; end\n")
    File.chmod(0o755, File.join(@dir, "a.rb"))
    cli(0, "--fix")
    assert_equal 0o755, File.stat(File.join(@dir, "a.rb")).mode & 0o777
    assert_equal "\uFEFF# declscope:shared(descendants)\nclass A; private def work = 1; end\n", File.read(File.join(@dir, "a.rb"))
  end

  def test_fix_on_a_later_line_below_a_byte_order_mark
    write("a.rb", "\uFEFFclass A\n  private def work = 1\nend\n")
    cli(0, "--fix")
    assert_equal "\uFEFFclass A\n  # declscope:shared(descendants)\n  private def work = 1\nend\n", File.read(File.join(@dir, "a.rb"))
  end

  def test_a_diff_of_several_places_in_a_file
    lines = Array.new(30) { |i| "  # Line #{i + 2}\n" }
    [1, 7, 14, 29].each { |i| lines[i] = "  private def odd#{i} = 1\n" }
    before = "class Odd\n#{lines.join}end"
    write("the odd.rb", before)
    write("use.rb", "class Use < Odd; def go = [odd1, odd7, odd14, odd29]; end\n")
    patch = cli(0, "--fix", "--diff", "the odd.rb")
    cli(0, "--fix", "the odd.rb")
    after = File.read(File.join(@dir, "the odd.rb"))
    hunks = patch.split(/^(?=@@)/).drop(1)
    assert_equal 3, hunks.size
    assert_equal ["--- a/the odd.rb\t", "+++ b/the odd.rb\t"], patch.lines(chomp: true).first(2)
    assert_equal ["--- a/a.rb", "+++ b/a.rb", "@@ -1,3 +1,4 @@"], cli(0, "--fix", "--diff", "a.rb").lines(chomp: true).first(3)
    hunks.each do |hunk|
      header, *changes = hunk.lines(chomp: true)
      numbers = header.scan(/\d+/).map(&:to_i)
      { "+" => before, "-" => after }.zip(numbers.each_slice(2)) do |(other, text), (line, size)|
        assert_equal text.lines(chomp: true)[line - 1, size], changes.reject { |change| change.start_with?(other, "\\") }.map { |change| change[1..] }, header
      end
    end
    write("the odd.rb", before)
    _, err, status = Open3.capture3("git", "apply", "-", stdin_data: patch, chdir: @dir)
    assert status.success?, err
    assert_equal after, File.read(File.join(@dir, "the odd.rb"))
  end

  def test_diff_says_what_it_cannot_fix
    write("a.rb", "class A\n  class Low\n    private def go = 1\n    def run = go\n  end\nend\n")
    write("b.rb", "class A\n  private_constant :Low\nend\n")
    write("c.rb", "class A; X = Low; end\n")
    assert_equal "declscope: 1 finding without an automatic fix\n", cli(3, "--fix", "--diff")
  end

  def test_prune_drops_resolved_entries_and_adds_none
    Dir.mkdir(File.join(@dir, "lib"))
    write("lib/c.rb", "class C; private def idle = 1; end")
    write("lib/d.rb", "class D < C; def run = idle; end")
    cli(0, "baseline")
    write("b.rb", "class B < A; def run = 1; end")
    write("lib/e.rb", "class E; private def extra = 1; end")
    write("lib/f.rb", "class F < E; def run = extra; end")
    cli(0, "baseline", "--prune", "a.rb", "b.rb")
    recorded = File.read(File.join(@dir, ".declscope-baseline.yaml"))
    refute_includes recorded, "A#work"
    assert_includes recorded, "C#idle"
    cli(0, "baseline", "--prune")
    recorded = File.read(File.join(@dir, ".declscope-baseline.yaml"))
    assert_includes recorded, "C#idle"
    refute_includes recorded, "E#extra"
    assert_includes cli(3), "E#extra"
  end

  def test_regeneration
    write(".declscope-baseline.yaml", "invalid: [")
    cli(0, "baseline")
    write("a.rb", "\nclass A\n  private def work = 1\nend\n")
    cli(0)
    write("a.rb", "class A; end")
    cli(0, "baseline")
    refute_includes File.read(File.join(@dir, ".declscope-baseline.yaml")), "A#work"
  end

  def test_test_only_use
    File.rename(File.join(@dir, "b.rb"), File.join(@dir, "b_spec.rb"))
    cli(0, "--no-test")
    assert_includes cli(0, "--fix", "--diff"), "# declscope:shared(test)"
  end

  def test_baseline_of_one_file_keeps_the_entries_of_others_in_its_directory
    write("c.rb", "class C; private def idle = 1; end")
    write("d.rb", "class D < C; def run = idle; end")
    cli(0, "baseline")
    before = File.read(File.join(@dir, ".declscope-baseline.yaml"))
    write("a.rb", "class A; end")
    cli(0, "baseline", "--merge", "c.rb")
    cli(0, "baseline", "--prune", "c.rb")
    assert_equal before, File.read(File.join(@dir, ".declscope-baseline.yaml"))
    cli(0, "baseline", "--prune", "a.rb")
    recorded = File.read(File.join(@dir, ".declscope-baseline.yaml"))
    refute_includes recorded, "A#work"
    assert_includes recorded, "C#idle"
    assert_includes cli(2, "baseline", "--since", "HEAD"), "invalid option: --since"
  end

  def test_baseline_says_what_it_drops
    write("c.rb", "class C; private def idle = 1; end")
    write("d.rb", "class D < C; def run = idle; end")
    path = File.join(File.realpath(@dir), ".declscope-baseline.yaml")
    assert_equal "Recorded 2 entries in #{path}\n", cli(0, "baseline")
    assert_equal "Recorded 1 entry in #{path}\n", cli(0, "baseline", "--merge", "c.rb")
    assert_equal "Recorded 1 entry in #{path}\nDropped 1 entry that it had; --merge keeps those of files outside the run\n",
                 cli(0, "baseline", "c.rb")
    write("d.rb", "class D; end")
    assert_equal "Dropped 1 entry from #{path}, 0 left\n", cli(0, "baseline", "--prune")
    write(".declscope-baseline.yaml", "<<<<<<< ours\n")
    assert_equal "Recorded 1 entry in #{path}\n", cli(0, "baseline")
    write("b.rb", "class B; end")
    assert_equal "Recorded 0 entries in #{path}\nDropped 1 entry that it had\n", cli(0, "baseline")
  end

  def test_a_single_baseline_never_replaces_a_source_or_config
    write(".declscope.yaml", "baseline: all.yaml\n")
    %w[a.rb .declscope.yaml].each do |name|
      before = File.read(File.join(@dir, name))
      assert_includes cli(2, "baseline", "-o", name), "refusing to overwrite a source or config: "
      assert_equal before, File.read(File.join(@dir, name))
    end
    cli(0, "baseline", "-o", "all.yaml")
    cli(0)
    ["[]", "packages: []", "packages: {1: {}}", "packages: {.: {boundary: {a: A#work}}}", "packages: {.: {boundary: {a: [1]}}}"].each do |text|
      write("all.yaml", text)
      assert_match(/\Adeclscope: invalid baseline: .*all\.yaml\n\z/, cli(2), text)
    end
  end

  def test_subdirectory_does_not_replace_root_baseline
    write("Gemfile", "")
    write(".declscope-baseline.yaml", "packages: {}\n")
    Dir.mkdir(File.join(@dir, "sub"))
    write("sub/child.rb", "class Child < A; def run = work; end")
    write("sub/local.rb", "class C; private def foo = 1; end")
    write("sub/other.rb", "class D < C; def run = foo; end")
    _, err, status = Open3.capture3(RbConfig.ruby, EXE, "baseline", chdir: File.join(@dir, "sub"))
    assert status.success?, err
    assert_equal "packages: {}\n", File.read(File.join(@dir, ".declscope-baseline.yaml"))
    assert_includes File.read(File.join(@dir, "sub/.declscope-baseline.yaml")), "C#foo"
    _, err, status = Open3.capture3(RbConfig.ruby, EXE, "baseline", "..", chdir: File.join(@dir, "sub"))
    assert_equal [2, "declscope: baseline outside the working directory requires -o\n"], [status.exitstatus, err]
    # A name of its own is what the configuration means, wherever the command runs.
    write(".declscope.yaml", "baseline: debt.yaml\n")
    write("debt.yaml", "packages: {}\n")
    _, err, status = Open3.capture3(RbConfig.ruby, EXE, "baseline", chdir: File.join(@dir, "sub"))
    assert status.success?, err
    assert_includes File.read(File.join(@dir, "debt.yaml")), "C#foo"
  end

  def test_files_that_cannot_be_read_as_usual
    write("deep.rb", "X = x#{".y" * 20_000}\n")
    assert_includes cli(1), "deep.rb:1:1: nested too deeply to analyze"
    assert_includes cli(3, "--allow-errors"), "left out deep.rb:1:1"
    File.delete(File.join(@dir, "deep.rb"))
    write("Gemfile", "")
    File.binwrite(File.join(@dir, "Gemfile.lock"), "GEM\n  specs:\n    a\xFF (1.0)\n    b (2.0)\n")
    refute_includes cli(3), "invalid byte"
  end

  def test_survey_can_report_failed_packages
    Dir.mkdir(File.join(@dir, "bad"))
    write("bad/error.rb", "def (")
    cli(1, "survey")
    data = JSON.parse(cli(0, "survey", "--allow-errors", "--format", "json"))
    assert_equal ["bad"], data.dig("checks", "typeCheck", "failed")
    assert_equal 1, data.dig("totals", "boundary", "found")
  end

  def test_inspect_empty_directory
    write(".declscope.yaml", "filter: {omit: ['*.rb']}")
    data = JSON.parse(cli(0, "inspect", ".", "--format", "json"))
    assert_empty data["namespaces"]
  end

  def test_inspect_reads_one_directory
    Dir.mkdir(File.join(@dir, "sub"))
    write("sub/low.rb", "class Low; private def work = 1; end\n")
    data = JSON.parse(cli(0, "inspect", ".", "--format", "json"))
    assert_equal %w[a b], data["namespaces"].map { |row| row["namespace"] }.sort
    [%w[a.rb], %w[. sub], []].each { |paths| assert_includes cli(2, "inspect", *paths), "inspect expects one directory" }
    assert_includes cli(0, "inspect", "--help"), "Usage: declscope"
  end

  def test_inspect_safe_rename_even_when_fixes_are_disabled
    write(".declscope.yaml", "rules: {naming: {qualify: always}}")
    write("b.rb", "class B; private def work = 1; end")
    write("other.rb", "class C; private def run = 1; def go = run; end")
    data = JSON.parse(cli(0, "inspect", ".", "--format", "json"))
    assert_equal true, data.fetch("names").find { |n| n["declaration"] == "C#run" }.fetch("fixable")
    assert_equal false, JSON.parse(cli(3, "--format", "json")).fetch("findings").first.fetch("fix")
  end

  def test_formats
    sarif = JSON.parse(cli(3, "--format", "sarif"))
    assert_equal "2.1.0", sarif["version"]
    result = sarif.dig("runs", 0, "results", 0)
    assert_equal ["boundary", "b.rb"], [result["ruleId"], result.dig("relatedLocations", 0, "physicalLocation", "artifactLocation", "uri")]
    gitlab = JSON.parse(cli(3, "--format", "gitlab"))
    assert_equal [{ "begin" => 2 }], gitlab.map { |d| d.dig("location", "lines") }
    rdjson = JSON.parse(cli(3, "--format", "rdjson"))
    suggestion = rdjson.dig("diagnostics", 0, "suggestions", 0)
    assert_equal [{ "line" => 2, "column" => 1 }, "  # declscope:shared(descendants)\n"],
                 [suggestion.dig("range", "start"), suggestion["text"]]
    finding = JSON.parse(cli(3, "--format", "json")).then { |doc| [doc["version"], doc.dig("findings", 0)] }
    assert_equal [1, "private", "shared(descendants)", ["static"]], [finding[0], *finding[1].values_at("scope", "needs", "evidence")]
  end

  def test_a_fingerprint_stays_with_its_finding
    write("a.rb", "class A\n  private def work = 1\n  private def rest = 1\nend\n")
    write("b.rb", "class B < A; def run = [work, rest]; end\n")
    fingerprints = -> { JSON.parse(cli(3, "--format", "gitlab")).to_h { |d| [d["description"][/A#\w+/], d["fingerprint"]] } }
    before = fingerprints.call
    assert_equal [%w[A#rest A#work], 2], [before.keys.sort, before.values.uniq.size]
    write("a.rb", "\n\nclass A\n  private def rest = 1\n  private def work = 1\nend\n")
    assert_equal before, fingerprints.call
  end

  def test_a_directory_that_cannot_be_read
    data = File.join(@dir, "db/data")
    FileUtils.mkdir_p(data)
    [0o000, 0o444].each do |mode|
      File.chmod(mode, data)
      skip "root reads everything" if File.stat(data).readable? && File.stat(data).executable?
      out, err, status = Open3.capture3(RbConfig.ruby, EXE, chdir: @dir)
      assert_equal 3, status.exitstatus
      assert_includes out, "A#work"
      assert_includes err, "left out db/data: no permission"
      _, err, = Open3.capture3(RbConfig.ruby, EXE, "rename", "A#work", "done", "--diff", chdir: @dir)
      assert_includes err, "left out db/data: no permission"
    end
  ensure
    File.chmod(0o755, data)
  end

  def test_a_file_that_cannot_be_read
    path = File.join(@dir, "secret.rb")
    File.write(path, "class Secret; end\n")
    File.chmod(0, path)
    skip "root reads everything" if File.stat(path).readable?
    out, err, status = Open3.capture3(RbConfig.ruby, EXE, chdir: @dir)
    assert_equal [3, "declscope: left out secret.rb: no permission to read the file\n"], [status.exitstatus, err.lines.first]
    assert_includes out, "A#work"
    workspace = Declscope::Workspace.new(root: File.realpath(@dir))
    workspace.open("secret.rb", "class Secret; end\n")
    assert_includes workspace.project.sources.map(&:path), "secret.rb"
    workspace.close("secret.rb")
    assert_equal ["secret.rb"], workspace.project.skipped.keys
    File.chmod(0o644, path)
    assert_empty workspace.project.skipped
  end

  # Linux allows such names. Elsewhere only git and an editor can tell of them.
  def test_paths_that_are_not_utf8
    git = ->(*args, **options) { Open3.capture2("git", "-C", @dir, *args, **options).tap { |_, status| assert status.success? }.first }
    write("b.rb", "class B < A; def run = work; end\n")
    # What is as it was needs a look at the earlier files.
    write("old.rb", "class Old\n  # declscope:shared(nobody)\n  private def own = 1\nend\n")
    git.call("init", "-q")
    git.call("add", ".")
    blob = git.call("hash-object", "-w", "--stdin", stdin_data: "class C < A; def run = work; end\n").strip
    names = %W[caf\xE9.rb caf\xE9/c.rb caf\xE9.png caf\xE9.erb]
    names.each { |name| git.call("update-index", "--add", "--cacheinfo", "100644,#{blob},#{name}") }
    git.call("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "init")
    write("b.rb", "class B < A; def run = [work]; end\n")
    out = cli(3, "--since", "HEAD")
    assert_includes out, "A#work"
    refute_includes out, "old.rb"

    workspace = Declscope::Workspace.new(root: File.realpath(@dir))
    names.each { |name| workspace.open(name, "class C < A; def run = work; end\n") }
    project = workspace.project
    assert_equal ["caf?.rb: the path is not in UTF-8", "caf?/c.rb: the path is not in UTF-8"], project.skipped.values.sort
    assert_equal %w[a.rb b.rb old.rb], project.sources.map(&:path)
    assert_includes project.excluded_names, "work"
  end

  def test_wrong_arguments
    { %w[server --config x.yaml] => [2, "server takes no arguments"], %w[mcp --root] => [2, "mcp takes only --root DIR"],
      %w[mcp --root nowhere] => [1, "No such file or directory: nowhere"],
      %w[baseline -o none/all.yaml] => [1, "No such file or directory - .*/none/all\\.yaml"],
      %w[--config none.yml] => [1, "No such file or directory: none.yml"] }.each do |args, (code, message)|
      _, err, status = Open3.capture3(RbConfig.ruby, EXE, *args, chdir: @dir)
      assert_equal code, status.exitstatus
      assert_match(/\Adeclscope: .*#{message}.*\n\z/, err)
    end
  end

  def test_places_beyond_ascii
    write("b.rb", "")
    write("日 #本.rb", "class B < A; def go = \"日本\" + work; end")
    location = JSON.parse(cli(3, "--format", "sarif")).dig("runs", 0, "results", 0, "relatedLocations", 0, "physicalLocation")
    assert_equal ["%E6%97%A5%20%23%E6%9C%AC.rb", 30], [location.dig("artifactLocation", "uri"), location.dig("region", "startColumn")]
    assert_equal 34, JSON.parse(cli(3, "--format", "json")).dig("findings", 0, "related", 0, "column")
  end

  def test_check_reports_findings_reached_from_the_files
    assert_includes cli(3, "check", "--files", "b.rb"), "A#work"
  end

  def test_since_and_diff_with_names_that_git_quotes
    names = ["my file", 'q"uote', "\u65E5\u672C"]
    names.each_with_index do |name, i|
      write("#{name}.rb", "# \u65E5\n\n\n\n\nclass N#{i}\n  private def work = 1\nend\n")
      write("#{name}_sub.rb", "class M#{i} < N#{i}; def run = work; end\n")
    end
    assert system("git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm x", chdir: @dir)
    names.each_with_index { |name, i| write("#{name}_sub.rb", "class M#{i} < N#{i}; def run = work; end # \u65E5\n") }
    env = { "LC_ALL" => "C" }
    out, err, = Open3.capture3(env, RbConfig.ruby, EXE, "--since", "HEAD", chdir: @dir)
    assert_equal names.sort, out.force_encoding("UTF-8").scan(/^(.*)\.rb:7:/).flatten.sort, err

    patch, = Open3.capture3(env, RbConfig.ruby, EXE, "--fix", "--diff", chdir: @dir)
    _, err, status = Open3.capture3("git", "apply", "-", stdin_data: patch, chdir: @dir)
    assert status.success?, err
    cli(0)
  end

  def test_since
    git = ->(*args) { system("git", "-C", @dir, *args, out: File::NULL, err: File::NULL) || flunk("git #{args}") }
    git.call("init", "-q")
    git.call("add", ".")
    git.call("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "init")
    assert_empty cli(0, "--since", "HEAD")
    write("c.rb", "class C < A; def call = work; end\n")
    assert_includes cli(3, "--since", "HEAD"), "c.rb:1"
    git.call("add", ".")
    assert_includes cli(3, "--since", "HEAD"), "A#work"
    cli(2, "--since", "no-such-rev")

    # Settings of the user's git must not hide a path.
    git.call("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "use")
    git.call("config", "diff.mnemonicPrefix", "true")
    write("c.rb", "class C < A; end\n")
    write("\u00e9.rb", "class E < A; end\n")
    git.call("add", ".")
    git.call("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "more")
    write("\u00e9.rb", "class E < A; def call = work; end\n")
    assert_includes cli(3, "--since", "HEAD"), "\u00e9.rb:1"
    git.call("config", "diff.interHunkContext", "9")
    write(".gitattributes", "*.rb binary\n")
    write("d.rb", "class D < A; def call = work; end\n\n\n\n")
    write("image.png", "\x89PNG\n\xff\n")
    git.call("add", ".")
    git.call("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "attributes")
    write("image.png", "\x89PNG\n\xfe\n")
    write("d.rb", "class D < A; def call = work; end\n# Another\n\n\n# Last\n")
    assert_empty cli(0, "--since", "HEAD")
    write("d.rb", "class D < A; def call = [work]; end\n\n\n\n")
    assert_includes cli(3, "--since", "HEAD"), "d.rb:1"
    assert_includes cli(2, "--since", "--output=kept"), "bad revision"

    # What another branch changed since this one left it is not this one's.
    git.call("branch", "other")
    git.call("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qam", "theirs")
    git.call("checkout", "-q", "other")
    assert_empty cli(0, "--since", "@{-1}")
  end

  def test_since_in_a_project_below_the_top_of_the_repository
    git = ->(*args) { system("git", "-C", @dir, *args, out: File::NULL, err: File::NULL) || flunk("git #{args}") }
    FileUtils.mkdir_p(File.join(@dir, "sub/tmp/declscope"))
    write("sub/Gemfile", "")
    write("sub/a.rb", "class A\n  private def work = 1\n\n  private def rest = 1\nend\n")
    write("sub/b.rb", "class B < A\n  # declscope:shraed\n  def run = 1\nend\n")
    git.call("init", "-q")
    git.call("add", ".")
    git.call("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "init")
    write("sub/b.rb", "class B < A\n  # declscope:privaet\n  def run = 1\n  def go = 2\n  def use = work\nend\n")
    found = lambda do
      out, = Open3.capture3({ "DECLSCOPE_SERVER" => "0" }, RbConfig.ruby, EXE, "--since", "HEAD", "--format", "json", chdir: File.join(@dir, "sub"))
      JSON.parse(out)["findings"].map { |d| [d["path"], d["line"], d["rule"]] }
    end
    assert_equal [["a.rb", 2, "boundary"], ["b.rb", 2, "directive"]], found.call
    # A record of a run does not keep the earlier state from being analyzed.
    write("sub/tmp/declscope/trace.json", JSON.generate(version: 1, files: {}, calls: []))
    write("sub/a.rb", "class A\n  private def work = 1\n\n  def rest = 1\n\n  # declscope:shraed\n  def last = 1\nend\n")
    assert_equal [["a.rb", 2, "boundary"], ["a.rb", 6, "directive"], ["b.rb", 2, "directive"]], found.call
  end

  def test_since_reports_a_declaration_that_lost_its_directive
    git = ->(*args) { system("git", "-C", @dir, *args, out: File::NULL, err: File::NULL) || flunk("git #{args}") }
    write("a.rb", "class A\n  def go = 1\n  # declscope:shared(descendants)\n  private def work = 1\nend\n")
    git.call("init", "-q")
    git.call("add", ".")
    git.call("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "init")
    write("a.rb", "class A\n  def go = 1\n  private def work = 1\nend\n")
    write("b.rb", "class B < A; def run = [work]; end\n")
    assert_match(/\A::error file=a\.rb,line=3,/, cli(3, "--since", "HEAD", "--format", "github"))
    # What comes one line later is as it was.
    write("a.rb", "class A\n  def go = 1\n\n  # Works.\n  private def work = 1\nend\n")
    git.call("add", ".")
    git.call("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "blank")
    write("a.rb", "class A\n  def go = 1\n  # Works.\n  private def work = 1\nend\n")
    assert_empty cli(0, "--since", "HEAD")
  end

  def test_since_reads_no_source_if_none_changed
    git = ->(*args) { system("git", "-C", @dir, *args, out: File::NULL, err: File::NULL) || flunk("git #{args}") }
    write("broken.rb", "class (\n")
    write("old.rb", "")
    git.call("init", "-q")
    git.call("add", ".")
    git.call("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "init")
    assert_empty cli(0, "--since", "HEAD")
    write("notes.md", "Notes\n")
    assert_empty JSON.parse(cli(0, "--since", "HEAD", "--format", "json"))["findings"]
    # An empty preview is no document either.
    assert_empty cli(0, "--since", "HEAD", "--format", "json", "--fix", "--diff")
    assert_includes cli(2, "--since", "HEAD", "no_such_dir"), "no such command, file or directory"
    File.delete(File.join(@dir, "old.rb"))
    assert_includes cli(1, "--since", "HEAD"), "broken.rb:1"
  end

  def test_since_tells_that_the_configuration_changed
    git = ->(*args) { system("git", "-C", @dir, *args, out: File::NULL, err: File::NULL) || flunk("git #{args}") }
    write("a.rb", "class A\n  def initialize = @x = 1\nend\n")
    write("b.rb", "class B < A\n  def get = @x\nend\n")
    write(".declscope.yaml", "rules:\n  boundary: off\n")
    %w[sub new].each { |dir| Dir.mkdir(File.join(@dir, dir)) }
    write("sub/.declscope.yml", "")
    write("x.declscope.yml", "")
    git.call("init", "-q")
    git.call("add", ".")
    git.call("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "init")
    told = lambda do |*args, dir: "."|
      _, err, status = Open3.capture3({ "DECLSCOPE_SERVER" => "0" }, RbConfig.ruby, EXE, "--since", "HEAD", *args, chdir: File.join(@dir, dir))
      assert_equal 0, status.exitstatus, err
      err.scan(/^declscope: (\S+) changed/).flatten
    end
    write("x.declscope.yml", "{}\n")
    write(".declscope-baseline.yml", "packages: {}\n")
    assert_empty told.call
    write(".declscope.yaml", "")
    assert_equal %w[.declscope.yaml], told.call
    assert_equal %w[x.declscope.yml], told.call("--config", "x.declscope.yml")
    File.delete(File.join(@dir, "sub/.declscope.yml"))
    write("new/.declscope.yml", "")
    assert_equal %w[.declscope.yaml new/.declscope.yml sub/.declscope.yml], told.call.sort
    assert_equal %w[.declscope.yml], told.call(dir: "sub")
  end

  def test_formats_for_reviews_point_at_changed_lines
    write("Gemfile", "")
    write("b.rb", "class B < A; end\n")
    assert system("git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm x", chdir: @dir)
    write("b.rb", "class B < A\n  def run = work\nend\n")
    run = ->(env, *args) { Open3.capture3(env, RbConfig.ruby, EXE, "--format", *args, chdir: @dir).first }
    none = { "GITHUB_WORKSPACE" => nil, "CI_PROJECT_DIR" => nil }
    assert_match(/\A::error file=a\.rb,line=2,/, run.call(none, "github"))
    out = run.call(none, "github", "--since", "HEAD")
    assert_match(/\A::error file=b\.rb,line=2,col=13,.*Declared at a\.rb:2$/, out)
    location = JSON.parse(run.call(none, "rdjson", "--since", "HEAD")).dig("diagnostics", 0, "location")
    assert_equal ["b.rb", 2], [location["path"], location.dig("range", "start", "line")]
    assert_equal "a.rb", JSON.parse(run.call(none, "json", "--since", "HEAD")).dig("findings", 0, "path")

    within = File.join(File.basename(File.realpath(@dir)), "b.rb")
    assert_includes run.call(none.merge("GITHUB_WORKSPACE" => File.dirname(@dir)), "github", "--since", "HEAD"), "file=#{within},"
    Dir.mktmpdir do |other|
      [@dir, other].each { |top| assert_includes run.call(none.merge("GITHUB_WORKSPACE" => top), "github", "--since", "HEAD"), "file=b.rb," }
    end
    quality = run.call(none.merge("CI_PROJECT_DIR" => File.dirname(@dir)), "gitlab", "--since", "HEAD")
    assert_equal within, JSON.parse(quality).dig(0, "location", "path")
  end

  def test_project_ends_at_the_repository
    write("Gemfile", "")
    write("gems.rb", "")
    FileUtils.mkdir_p(File.join(@dir, "inner/lib"))
    root = -> { Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-r", "declscope", "-e", "puts Declscope::Project.root", chdir: File.join(@dir, "inner/lib")).first.strip }
    assert_equal File.realpath(@dir), root.call
    assert system("git init -q", chdir: File.join(@dir, "inner"))
    assert_equal File.realpath(File.join(@dir, "inner/lib")), root.call
  end

  def test_since_reads_the_changes_inside_a_submodule
    git = lambda do |dir, *args|
      system("git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "protocol.file.allow=always", *args,
             out: File::NULL, err: File::NULL) || flunk("git #{args}")
    end
    Dir.mktmpdir do |library|
      File.write(File.join(library, "base.rb"), "class Base\n  private def one = 1\n  private def two = 2\nend\n")
      File.write(File.join(library, "child.rb"), "class Child < Base\n  X = 0\n  def go = one\nend\n")
      [%w[init -q], %w[add .], %w[commit -qm base]].each { |args| git.call(library, *args) }
      write("Gemfile", "")
      [%w[init -q], ["submodule", "add", library, "sub"], %w[add .], %w[commit -qm init]].each { |args| git.call(@dir, *args) }
    end
    write("sub/child.rb", "class Child < Base\n  X = 1\n  def go = one\nend\n")
    assert_empty cli(0, "--since", "HEAD")
    write("sub/child.rb", "class Child < Base\n  X = 1\n  def go = one\n  def run = two\nend\n")
    assert_includes cli(3, "--since", "HEAD"), "sub/base.rb:3"
    git.call(File.join(@dir, "sub"), "commit", "-qam", "use")
    git.call(@dir, "commit", "-qam", "update")
    out = cli(3, "--since", "HEAD^")
    assert_includes out, "sub/base.rb:3"
    refute_includes out, "sub/base.rb:2"
  end

  def test_since_with_files_that_come_and_go
    git = ->(*args) { system("git", "-C", @dir, "-c", "user.name=t", "-c", "user.email=t@example.com", *args, out: File::NULL, err: File::NULL) || flunk("git #{args}") }
    write("Gemfile", "")
    write("notes.md", "a\nb\n")
    write("b.rb", "class B; end\n")
    git.call("init", "-q")
    git.call("add", ".")
    git.call("commit", "-qm", "init")
    File.delete(File.join(@dir, "notes.md"))
    changes = -> { Declscope::Changes.new(@dir, "HEAD") }
    refute changes.call.relevant?
    File.delete(File.join(@dir, "b.rb"))
    write("new.rb", "class New < A; def run = work; end\n")
    write("logo.png", "\0")
    git.call("add", ".")
    write("later.rb", "")
    assert changes.call.relevant?
    assert_equal({ "b.rb" => "class B; end\n", "logo.png" => "", "new.rb" => "", "notes.md" => "", "later.rb" => "" }, changes.call.before)
    assert_includes cli(3, "--since", "HEAD"), "A#work"
    error = assert_raises(ArgumentError) { Declscope::Changes.new(@dir, "nope") }
    refute_includes error.message, "This clone lacks"
    Dir.mktmpdir do |other|
      assert_match(/\A--since: .*not a git repository/, assert_raises(ArgumentError) { Declscope::Changes.new(other, "HEAD") }.message)
    end
  end

  def test_since_in_a_clone_without_history
    git = ->(dir, *args) { system("git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com", *args, out: File::NULL, err: File::NULL) || flunk("git #{args}") }
    write("Gemfile", "")
    git.call(@dir, "init", "-q")
    git.call(@dir, "add", ".")
    git.call(@dir, "commit", "-qm", "init")
    write("c.rb", "class C < A; def call = work; end\n")
    git.call(@dir, "add", ".")
    git.call(@dir, "commit", "-qm", "use")
    Dir.mktmpdir do |clones|
      [1, 2].each { |depth| git.call(clones, "clone", "-q", "--depth", depth.to_s, "file://#{@dir}", depth.to_s) }
      results = [1, 2].map { |depth| Open3.capture3(RbConfig.ruby, EXE, "--since", "HEAD^", chdir: File.join(clones, depth.to_s)) }
      assert_includes results.first[1], "fetch-depth: 2"
      assert_equal [2, 3], results.map { |_, _, status| status.exitstatus }
    end
  end

  def test_since_reports_what_a_change_brings_about_elsewhere
    git = ->(*args) { system("git", "-C", @dir, "-c", "user.name=t", "-c", "user.email=t@example.com", *args, out: File::NULL, err: File::NULL) || flunk("git #{args}") }
    write("Gemfile", "")
    write("a.rb", "class A\n  def odd_open = 1\n\n  def go = odd_kept\n\n  private def odd_kept = 1\nend\n")
    write("b.rb", "class B < Middle; def run = odd_open; end\n")
    Dir.mkdir(File.join(@dir, "old"))
    write("old/middle.rb", "class Middle < A; def other = odd_kept; end\n")
    git.call("init", "-q")
    git.call("add", ".")
    git.call("commit", "-qm", "init")
    git.call("mv", "old", "new")
    out = cli(3, "--since", "HEAD")
    assert_includes out, "A#odd_kept"
    refute_includes out, "A#odd_open"
    git.call("commit", "-qm", "move")

    write("a.rb", "class A\n  def odd_open = 1\n\n  def go = 1\n\n  private def odd_kept = 1\n  private :odd_open\nend\n")
    out = cli(3, "--since", "HEAD")
    assert_includes out, "A#odd_open"
    refute_includes out, "A#odd_kept"
    assert_empty cli(0, "dead", "--since", "HEAD")
    write("new/middle.rb", "class Middle < A; end\n")
    assert_includes cli(3, "dead", "--since", "HEAD"), "a.rb:6:15: nothing refers to private method A#odd_kept"
  end

  def test_explain_the_declaration_or_use_at_a_column
    write("a.rb", "class A; private def work = 1; private def rest = 2; end\n")
    write("b.rb", "class B < A; def run = work + rest; end\n")
    { "a.rb:1:22" => "A#work", "a.rb:1:45" => "A#rest", "b.rb:1:24" => "A#work", "b.rb:1:32" => "A#rest" }.each do |place, name|
      assert_equal [name], cli(0, "explain", place).scan(/method (A#\w+)/).flatten.uniq, place
    end
    assert_equal %w[A#work A#rest], cli(0, "explain", "b.rb:1").scan(/method (A#\w+)/).flatten.uniq
  end

  def test_explain_contract_and_map
    text = cli(0, "explain", "b.rb:1:24")
    assert_includes text, "declaration: method A#work (a.rb:2:15, private)"
    assert_includes text, "relation: descendants"
    assert_includes text, "resolve: add # declscope:shared(descendants)"
    data = JSON.parse(cli(0, "explain", "a.rb:2", "--format", "json"))
    assert_equal ["b.rb:1:24"], data["uses"].map { |u| u["location"] }
    assert_includes cli(0, "contract", "a.rb"), "A#work  private, used from b, crossing"
    assert_includes cli(0, "contract", "b.rb"), "of other files used here\n  A#work  a.rb, private, crossing\n"
    Dir.mkdir(File.join(@dir, "v2"))
    write("v2/a.rb", "class C < A\n  def run = work\nend\n")
    assert_includes cli(0, "contract", "a.rb"), "A#work  private, used from b, v2/a, crossing"
    write("v2/a.rb", "class P\n  def get = @x ||= 1\nend\n")
    write("c.rb", "class Q < P\n  def get = @x ||= 2\nend\n")
    assert_includes cli(0, "contract", "c.rb"), "of other files used here\n  (none)\n"
    %w[c.rb v2/a.rb].each { |path| File.delete(File.join(@dir, path)) }
    map = cli(0, "map", "A")
    assert_includes map, 'f1 -- "work: descendants" --> f0'
    assert_includes cli(2, "map", "A", "--format", "json"), "invalid argument: --format json"
    write("m.rb", "class A\n  private def one = 1\n  private def two = 2\nend\n")
    write("n.rb", "class A\n  private def alone = 1\nend\n")
    write("o.rb", "class E < A\n  def go = two + one\nend\n")
    map = cli(0, "map", "A")
    assert_match(/-- "one, two: descendants" -->/, map)
    refute_includes map, "n.rb"
    %w[m.rb n.rb o.rb].each { |path| File.delete(File.join(@dir, path)) }
    cli(2, "explain", "a.rb:9")
    write("d.rb", "class D < A\n  def run = work\n  def twice = work + work\nend\n")
    write("a.rb", "class A\n  private def work = 1\n  def run = work\nend\n")
    assert_equal [%(  b.rb:1:24: namespace "b", descendants, not admitted), %(  d.rb:2:13: namespace "d", descendants, not admitted, also at line 3),
                  %(  a.rb:3:13: namespace "a", no relation, admitted)], cli(0, "explain", "A#work").lines(chomp: true).last(3)
    assert_equal cli(0, "explain", "a.rb:2"), cli(0, "explain", "A#work")
    assert_includes cli(2, "explain", "A#wrk"), "no declaration A#wrk. Did you mean A#work?"
    Dir.mktmpdir do |other|
      File.symlink(File.realpath(@dir), link = File.join(other, "link"))
      assert_equal cli(0, "contract", "a.rb"), cli(0, "contract", File.join(link, "a.rb"))
    end
    assert_includes cli(2, "explain", "B#work"), "no declaration B#work. Did you mean A#work?"
    assert_includes cli(2, "explain", "a.rb"), "no declaration a.rb: give PATH:LINE[:COLUMN]"
    assert_equal cli(0, "rename", "a.rb:2:15", "job", "--diff"), cli(0, "rename", "A#work", "job", "--diff")
    write("low.rb", "class A\n  class Low; end\nend\n")
    write("top.rb", "class A\n  X = Low\n  private_constant :Low\nend\n")
    assert_includes cli(0, "explain", "top.rb:2:7"), "verdict: admitted by the private_constant in top.rb"
  end
end
