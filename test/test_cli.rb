require "minitest/autorun"
require "open3"
require "tmpdir"
require "json"

class CLITest < Minitest::Test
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
    assert_empty cli(0, "b.rb")
    assert_includes cli(3, "--format", "github"), "::error file=a.rb"
    assert_includes cli(0, "--fix", "--diff"), "+  # declscope:shared"
    cli(3)
    cli(0, "--fix")
    cli(0)
  end

  def test_failure_codes
    cli(2, "--diff")
    cli(2, "--format", "xml")
    write("bad.rb", "class (")
    assert_includes cli(1, "a.rb"), "bad.rb"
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

  def test_inspect_safe_rename_even_when_fixes_are_disabled
    write(".declscope.yaml", "rules: {naming: {qualify: always}}")
    write("b.rb", "class B; private def work = 1; end")
    write("other.rb", "class C; private def run = 1; end")
    data = JSON.parse(cli(0, "inspect", ".", "--format", "json"))
    assert_equal true, data.fetch("names").find { |n| n["declaration"] == "C#run" }.fetch("fixable")
    assert_equal false, JSON.parse(cli(3, "--format", "json")).first.fetch("fix")
  end
end
