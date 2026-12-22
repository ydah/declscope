# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "json"
require "fileutils"
require_relative "../lib/declscope"
require_relative "../lib/declscope/query"
begin
  require "json_schemer"
rescue LoadError
  nil
end

class FixturesTest < Minitest::Test
  EXE = File.expand_path("../exe/declscope", __dir__)
  WANT = /#.*?\bwant((?:\s+"(?:[^"\\]|\\.)*")+)\s*\z/

  def command(*args, codes: [0, 3])
    out, err, status = Open3.capture3(RbConfig.ruby, EXE, *args)
    assert_includes codes, status.exitstatus, err
    out
  end

  SCHEMA = defined?(JSONSchemer) &&
           JSONSchemer.schema(JSON.parse(File.read(File.expand_path("../docs/output.schema.json", __dir__))))

  def findings
    output = JSON.parse(command("--format", "json"))
    assert_empty SCHEMA.validate(output).map { |error| error["error"] } if SCHEMA
    output.fetch("findings")
  end

  def check_wants(actual)
    pending = actual.dup
    Dir.glob("**/*.rb").each do |file|
      File.foreach(file).with_index(1) do |line, num|
        next unless (match = WANT.match(line))

        match[1].scan(/"((?:[^"\\]|\\.)*)"/).each do |(pattern)|
          regex = Regexp.new(pattern.gsub('\\"', '"'))
          index = pending.index { |d| d["path"] == file && d["line"] == num && regex.match?(d["message"]) }
          assert index, "#{file}:#{num} missing #{regex.inspect} in #{pending}"
          pending.delete_at(index)
        end
      end
    end
    assert_empty pending
  end

  Dir.glob(File.join(__dir__, "fixtures/src/*")).each do |fixture|
    define_method("test_#{File.basename(fixture)}") do
      Dir.mktmpdir do |dir|
        FileUtils.cp_r("#{fixture}/.", dir)
        Dir.chdir(dir) do
          before = findings
          check_wants(before)
          check_explanations(before)
          expected = Dir.glob("**/*.rb").to_h do |file|
            [file, File.binread(File.exist?("#{file}.golden") ? "#{file}.golden" : file)]
          end
          output = run_example
          command("--fix")
          expected.each { |path, bytes| assert_equal bytes, File.binread(path), path }
          after = findings
          key = ->(d) { d.values_at("path", "rule", "message") }
          allowed = before.reject { |d| d["fix"] }.map(&key)
          after.each { |d| assert_includes allowed, key.call(d) }
          assert_equal output, run_example
        end
      end
    end
  end

  # Every reported use resolves to the declaration for a reason that can be shown.
  def check_explanations(findings)
    query = Declscope::Query.new(Declscope::Analysis.new(Declscope::Project.new(root: Dir.pwd)))
    findings.select { |d| d["rule"] == "boundary" }.each do |d|
      d["related"].each do |use|
        pairs = query.uses_at(*use.values_at("path", "line", "column"))
        pair = pairs.find { |_, site| site.label == d["declaration"] }
        assert pair, "no explanation for #{use} of #{d['declaration']}"
        assert_match(/ancestors of .*\n  2\. .*found.*\n  declaration: /, query.explain_text(query.explain_use(*pair)))
      end
    end
  end

  def run_example
    return "" unless File.exist?("run")

    out, status = Open3.capture2(RbConfig.ruby, "run")
    assert status.success?
    out
  end
end
