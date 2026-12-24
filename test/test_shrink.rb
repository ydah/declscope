require "minitest/autorun"
require "tmpdir"
require "open3"
require "json"

class ShrinkTest < Minitest::Test
  EXE = File.expand_path("../exe/declscope", __dir__)

  def test_report_only_internal_methods
    Dir.mktmpdir do |dir|
      file = File.join(dir, "item.rb")
      text = <<~CODE
        class Item
          def candidate = 1
          def run = candidate + ignored + (matched? ? in_an_example : 0)
          def called_by_a_framework(n) = n.zero? ? 0 : called_by_a_framework(n - 1)
          def reflected = 2
          def rendered = 3
          def matched? = true
          def in_an_example = 6
          def self.external = 4
          # declscope:ignore overpublic
          def ignored = 5
        end
        Item.external
        Item.new.run
        expect(Item.new).to be_matched
        Item.new.send(:reflected)
        run_ruby("puts Item.new.in_an_example")
      CODE
      File.write(file, text)
      File.write(File.join(dir, "view.erb"), "<%= item.rendered %>")
      run = ->(*args) { Open3.capture3(RbConfig.ruby, EXE, *args, chdir: dir) }
      out, err, status = run.call("shrink", "--format", "json")
      assert_equal 3, status.exitstatus, err
      findings = JSON.parse(out).fetch("findings")
      assert_equal ["overpublic"], findings.map { |d| d["rule"] }
      assert_match(/candidate/, findings.first["message"])
      refute findings.first["fix"]
      assert_equal 2, run.call("shrink", "--fix").last.exitstatus
      assert_equal text, File.read(file)
      File.write(File.join(dir, "item.gemspec"), "")
      assert run.call("shrink").last.success?
      File.write(File.join(dir, ".declscope.yaml"), "internal: ['.']")
      assert_equal 3, run.call("shrink").last.exitstatus
      assert run.call("baseline").last.success?
      assert run.call("shrink").last.success?
    end
  end

  def test_internal_calls_and_merge_without_shrink
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "a.rb"), <<~CODE)
        class A
          def helper = 1
          def used_by_name = 2
          def run = helper + send(:used_by_name)
        end
      CODE
      out, err, status = Open3.capture3(RbConfig.ruby, EXE, "baseline", chdir: dir)
      assert status.success?, out + err
      path = File.join(dir, ".declscope-baseline.yaml")
      before = File.read(path)
      assert_includes before, "A#helper"
      refute_includes before, "A#used_by_name"
      assert Open3.capture3(RbConfig.ruby, EXE, "baseline", "--no-shrink", "--merge", chdir: dir).last.success?
      assert_equal before, File.read(path)
    end
  end
end
