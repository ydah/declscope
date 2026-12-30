require "minitest/autorun"
require "tmpdir"
require "open3"
require "json"

class ShrinkTest < Minitest::Test
  parallelize_me!

  EXE = File.expand_path("../exe/declscope", __dir__)

  def test_report_only_internal_methods
    Dir.mktmpdir do |dir|
      file = File.join(dir, "item.rb")
      text = <<~CODE
        class Item
          def candidate = 1
          private def hidden = @seen ||= 1
          def run = candidate + ignored + hidden + (matched? ? in_an_example : 0)
          def called_by_a_framework(n) = n.zero? ? 0 : called_by_a_framework(n - 1)
          def reflected = 2
          def rendered = 3
          def matched? = true
          def nesting
            def nested = 7
            nested
          end
          def in_an_example = 6
          def joined = def inner = 8
          def outer = [joined, inner]
          # declscope:ignore boundary
          # declscope:shraed
          def self.external = 4
          # declscope:ignore overpublic
          def ignored = 5
        end
        class Sub < Item; def other = hidden; end
        Item.external
        Item.new.run
        Item.new.outer + Item.new.joined
        Sub.new.other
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
      _, err, status = run.call("shrink")
      assert status.success?
      assert_match(/left out 2 files of gems/, err)
      File.write(File.join(dir, ".declscope.yaml"), "internal: ['.']")
      _, err, status = run.call("shrink")
      assert_equal 3, status.exitstatus
      assert_empty err.lines.grep(/left out|internal/)
      File.write(File.join(dir, ".declscope.yaml"), "internal: [libs, item.rb, ../nowhere/lib, '.']")
      wrong = %w[libs item.rb ../nowhere/lib].map { |path| "declscope: internal: #{File.expand_path(path, File.realpath(dir))} is no directory with source files\n" }
      assert_equal wrong, run.call("shrink")[1].lines.grep(/internal/)
      assert_empty run.call[1].lines.grep(/internal/)
      assert run.call("baseline").last.success?
      assert run.call("shrink").last.success?
    end
  end

  def test_only_public_methods
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "item.rb"), "class Item\n  LIMIT = 1\n  def open = 1\n  private def shut = LIMIT\n  private def lent = 2\n  def run = open + shut + (@seen ||= lent)\nend\n")
      File.write(File.join(dir, "sub.rb"), "class Sub < Item; def other = run + lent; end\n")
      found = lambda do |*args|
        out, err, = Open3.capture3(RbConfig.ruby, EXE, *args, "--format", "json", chdir: dir)
        JSON.parse(out).fetch("findings").map { |d| [d["rule"], d["declaration"]] }.tap { assert_empty err }
      end
      assert_equal [["overpublic", "method Item#open"]], found.call("shrink")
      assert_equal [["boundary", "method Item#lent"]], found.call
    end
  end

  def test_what_ruby_calls_on_an_object
    Dir.mktmpdir do |dir|
      names = %w[to_s each to_h deconstruct succ step]
      File.write(File.join(dir, "item.rb"), "class Item\n  def run = [#{names.join(", ")}]\n#{names.map { |name| "  def #{name} = 1\n" }.join}end\nItem.new.run\n")
      out, = Open3.capture3(RbConfig.ruby, EXE, "shrink", "--format", "json", chdir: dir)
      assert_equal ["method Item#step"], JSON.parse(out)["findings"].map { |d| d["declaration"] }
      %w[Item Wrong].zip(["", " < StandardError"]) { |name, base| File.write(File.join(dir, "#{name.downcase}.rb"), "class #{name}#{base}\n  def run = message\n  def message = 1\nend\n#{name}.new.run\n") }
      out, = Open3.capture3(RbConfig.ruby, EXE, "shrink", "--format", "json", chdir: dir)
      assert_equal ["method Item#message"], JSON.parse(out)["findings"].map { |d| d["declaration"] }
    end
  end

  def test_how_to_make_a_class_method_private
    Dir.mktmpdir do |dir|
      code = "class Item\n  def self.build = made\n  def self.made = 1\n  class << self\n    def run = step\n    def step = 1\n  end\nend\nItem.build\nItem.run\n"
      File.write(File.join(dir, "item.rb"), code)
      out, = Open3.capture3(RbConfig.ruby, EXE, "shrink", "--format", "json", chdir: dir)
      assert_equal ["it private with private_class_method", "it private"], JSON.parse(out)["findings"].map { |d| d["message"][/it private.*/] }
    end
  end

  def test_a_reader_whose_writer_other_code_calls
    Dir.mktmpdir do |dir|
      code = "class Item\n  attr_accessor :outer, :inner\n  def run = outer + inner + (self.inner = 1)\nend\nItem.new.outer = 1\nItem.new.run\n"
      File.write(File.join(dir, "item.rb"), code)
      out, = Open3.capture3(RbConfig.ruby, EXE, "shrink", "--format", "json", chdir: dir)
      assert_equal ["it private but not outer=", "it private"], JSON.parse(out)["findings"].map { |d| d["message"][/it private.*/] }
    end
  end

  def test_accessors_that_other_code_assigns_in_other_ways
    Dir.mktmpdir do |dir|
      code = <<~CODE
        class Item
          attr_accessor :count, :size, :own
          def run = [count, size, own, self.count = 1, self.size = 1, self.own = 1]
        end
        item = Item.new
        item.run
        item.count += 1
        item.size, rest = 1, 2
      CODE
      File.write(File.join(dir, "item.rb"), code)
      out, = Open3.capture3(RbConfig.ruby, EXE, "shrink", "--format", "json", chdir: dir)
      assert_equal ["size it private but not size=", "own it private"], JSON.parse(out)["findings"].map { |d| d["message"].then { |text| "#{text[/#(\w+)/, 1]} #{text[/it private.*/]}" } }
    end
  end

  def test_an_application_with_a_gem_in_it
    Dir.mktmpdir do |dir|
      Dir.mkdir(File.join(dir, "gems"))
      File.write(File.join(dir, "gems/own.gemspec"), "")
      %w[app gems/own gemsmith].each { |name| File.write(File.join(dir, "#{name}.rb"), "class #{name[/\w+\z/].capitalize}\n  def step = 1\n  def run = step\nend\n") }
      out, err, = Open3.capture3(RbConfig.ruby, EXE, "shrink", "--format", "json", chdir: dir)
      assert_equal %w[app.rb gemsmith.rb], JSON.parse(out)["findings"].map { |d| d["path"] }
      assert_match(/left out 2 files of gems/, err)
    end
  end

  def test_an_override_of_a_method_from_a_library
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "Gemfile"), "")
      File.write(File.join(dir, "account.rb"), <<~RUBY)
        class Base
          private def seen = 1
        end
        class Account < Base
          include Library::Recoverable
          def go = [unseen, seen, own]
          def unseen = super
          def seen = super
          def own = 1
        end
      RUBY
      out, = Open3.capture3(RbConfig.ruby, EXE, "shrink", "--format", "json", chdir: dir)
      assert_equal %w[Account#own Account#seen], JSON.parse(out)["findings"].map { |d| d["message"][/Account#\w+/] }.sort
    end
  end

  def test_an_override_that_the_module_above_calls_with_public_send
    Dir.mktmpdir do |dir|
      { "public_send(:step)" => 0, "[step, public_send(name)]" => 0, "step" => 3 }.each do |call, status|
        above = "module Steps\n  def step = 0\n  def run = #{call}\nend\n"
        File.write(File.join(dir, "item.rb"), "#{above}class Item\n  include Steps\n  def step = super + 1\n  def go = step\nend\nItem.new.run\nItem.new.go\n")
        out, _, result = Open3.capture3(RbConfig.ruby, EXE, "shrink", chdir: dir)
        assert_equal status, result.exitstatus, out
      end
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
