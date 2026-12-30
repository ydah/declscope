require "minitest/autorun"
require "tmpdir"
require "open3"
require "json"
require "minitest/mock"
require "declscope"
require "declscope/unreferenced"
require "declscope/workspace"

class DeadTest < Minitest::Test
  parallelize_me!

  EXE = File.expand_path("../exe/declscope", __dir__)

  def dead(files)
    Dir.mktmpdir do |dir|
      files.each do |path, text|
        FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
        File.write(File.join(dir, path), text)
      end
      out, err, status = Open3.capture3(RbConfig.ruby, EXE, "dead", "--format", "json", chdir: dir)
      assert_includes [0, 3], status.exitstatus, err
      [JSON.parse(out).fetch("findings").map { |d| d["declaration"] }, err]
    end
  end

  def test_an_override_of_a_mixin_that_unknown_code_includes_is_not_dead
    found, = dead("a.rb" => "class A\n  private def ripen_quince = 1\n  private def spare_quince = 1\nend\n",
                  "b.rb" => "module Runs\n  def run = ripen_quince\n  private def ripen_quince = nil\nend\n", "c.rb" => "KINDS.each { |k| k.include(Runs) }\n")
    assert_equal ["method A#spare_quince"], found
  end

  def test_a_variable_that_a_reader_of_an_unplaced_mixin_reads
    files = { "part.rb" => "module Part\n  attr_reader :seen\nend\n", "a.rb" => "class A\n  def initialize\n    @seen = 1\n    @lost = 2\n    extend Part\n  end\nend\n" }
    assert_equal ['ivar A#@lost'], dead(files).first
  end

  def test_tasks_of_bake_are_run_by_their_path
    task = "def ripen_quince = 1\nclass Quince\n  private def spare_quince = 1\nend\n"
    found, = dead("bake.rb" => task, "bake/fruit.rb" => "def peel_quince = 1\n", "lib/fruit.rb" => "def core_quince = 1\n")
    assert_equal ["method Object#core_quince", "method Quince#spare_quince"], found.sort
  end

  def test_only_declarations_without_any_reference
    found, = dead("harvester.rb" => <<~'CODE', "view.tt" => "<%= shown_in_template %>")
      class Harvester
        UNUSED = 1
        USED = 2
        private_constant :UNUSED, :USED
        PATTERN = "(send #matched?)"
        def visit(node) = Names.new("visit_#{node}") + USED

        private

        def visit_leaf = 1
        def matched? = true
        def forgotten = 1
        def recursive(n) = n.zero? ? 0 : recursive(n - 1)
        def shown_in_template = 1
        # declscope:ignore unreferenced -- called from a console
        def kept = 1
      end
    CODE
    assert_equal ["constant Harvester::UNUSED", "method Harvester#forgotten", "method Harvester#recursive"], found
  end

  def test_a_use_at_the_place_where_another_file_has_the_declaration
    code = "class A\n  private def rest = [#{(1..20).to_a.join(", ")}]\nend\n"
    assert_empty dead("a.rb" => code, "b.rb" => "class B < A; def go = p(rest); end\n").first
  end

  def test_a_computed_name_reaches_private_methods_only_through_calls_that_ignore_visibility
    { "public_send(name)" => 1, "respond_to?(name)" => 1, "respond_to?(name, true)" => 0, "send(name)" => 0 }.each do |call, count|
      found, = dead("widget.rb" => "class Widget\n  def run(name) = #{call}\n  private def forgotten = 1\nend\n")
      assert_equal count, found.size, call
    end
  end

  def test_a_name_with_known_ends_is_another_one
    { "send(:\"fetch_\#{name}\")" => 1, "send(\"\#{name}_ripe\")" => 1, "send(\"stew_\#{name}\")" => 0, "send(\"\#{name}_quince\")" => 0, "send(\"\#{name}\")" => 0 }.each do |call, count|
      found, = dead("widget.rb" => "class Harvester\n  def run(name) = #{call}\n  private def stew_quince = 1\nend\n")
      assert_equal count, found.size, call
    end
    japanese = "class Harvester\n  def run(name) = send(\"煮\#{name}\")\n  private def 煮る = 1\n  private def 焼く = 2\nend\n"
    assert_equal ["method Harvester#焼く"], dead("widget.rb" => japanese).first
  end

  def test_what_ruby_calls_on_an_object_though_it_is_private
    names = %w[to_ary to_str inspect instance_variables_to_inspect coerce backtrace stew_quince]
    found, = dead("widget.rb" => "class Harvester\n  private\n#{names.map { |name| "  def #{name} = nil\n" }.join}end\n")
    assert_equal ["method Harvester#stew_quince"], found
  end

  def test_calls_of_a_method_of_the_same_name_on_other_objects
    card = "class Card\n  private def title = 1\nend\n"
    post = "class Post\n  def title = 2\n  def show(other) = other.title\nend\n"
    { "" => 1, "Card.new.send(:title)" => 0, "class Gold < Card; def show = title; end" => 0 }.each do |code, count|
      found, = dead("card.rb" => card, "post.rb" => post + code)
      assert_equal count, found.size, code
    end
  end

  def test_a_use_at_the_same_place_of_another_file
    own = "class A\n  private def ripen_quince = 1\nend\n"
    use = "class B < A; def run = ripen_quince; end\n"
    assert_includes own.index("private")..own.index("1"), use.index("ripen_quince")
    assert_empty dead("a.rb" => own, "b.rb" => use).first
  end

  def test_a_multiple_assignment_calls_a_writer
    found, = dead("widget.rb" => <<~CODE)
      class Widget
        def run(other) = (self.level, other.depth = 1, 2)
        private
        def level=(value); end
        def depth=(value); end
        def width=(value); end
      end
    CODE
    # Ruby refuses other.depth = 2 for a private writer.
    assert_equal ["method Widget#depth=", "method Widget#width="], found
  end

  def test_a_method_that_overrides_or_is_reachable_by_eval
    found, = dead("page.rb" => <<~CODE, "console.rb" => <<~CODE)
      class Page
        def render = part
        private
        def part = 1
      end

      class Cover < Page
        private
        def part = 2
        def extra_ornament = 3
      end
    CODE
      class Console
        def run(code) = instance_eval(code)
        private
        def typed_by_the_user = 1
      end
    CODE
    assert_equal ["method Cover#extra_ornament"], found
  end

  def test_overrides_of_code_outside_the_project
    found, err = dead("app.rb" => <<~CODE)
      class Server < Vendor::Server
        private
        def handle_odd_request = 1
      end

      # Set reopens a class of the standard library, which has a method read_body_0.
      class Set
        private
        def forgotten_helper = 1
        def read_body_0 = 1
      end
    CODE
    assert_equal ["method Set#forgotten_helper"], found
    assert_match(/without a Gemfile.lock no gem was read/, err)
    assert_match(/left out 1 declaration that/, err)
    # Bundler has a module of this name, which says nothing about the one here.
    found, err = dead("app.rb" => "class Linter < Plugin\n  private def odd_hook = 1\nend\n")
    assert_empty found
    assert_match(/left out 1 declaration that/, err)
  end

  def test_a_private_method_that_a_subclass_makes_public
    { "public(*Card.private_instance_methods(false))" => 0, "public(*%i[total])" => 1 }.each do |code, count|
      found, = dead("card.rb" => "class Card\n  private def title = 1\nend\n", "gold.rb" => <<~CODE)
        class Gold < Card
          #{code}
          def self.show = new.title
        end
      CODE
      assert_equal count, found.size, code
    end
  end

  def test_a_variable_of_the_class_that_takes_a_concern
    code = "module Audited\n  included do\n    @level = 1\n  end\n" \
           "  class_methods do\n    def level = @level\n    def level_is(value) = @level = value\n  end\nend\n"
    assert_empty dead("audited.rb" => code, "book.rb" => "class Book\n  include Audited\nend\n").first
  end

  def test_gems_that_cannot_be_read
    found, err = dead("Gemfile.lock" => "GEM\n  specs:\n    odd_vendor (9.9)\n", "app.rb" => <<~CODE)
      module OddVendor
        class CLI
          private def print_odd_banner = 1
        end
      end

      class Export < Net::OptionParser
        private def odd_data = 1
      end

      class OddFailure < StandardError
        private def forgotten_reason = 1
      end

      class Ledger
        def run(other) = super.tap { other.with(odd_total: 1) }
        private
        attr_writer :odd_total
        def odd_entry = super
      end
    CODE
    assert_equal ["method OddFailure#forgotten_reason"], found
    assert_match(/left out 2 declarations that/, err)
    refute_match(/without a Gemfile.lock/, err)
  end

  def test_gems_with_a_path
    lock = ->(path) { "PATH\n  remote: #{path}\n  specs:\n    prism (#{Gem.loaded_specs.fetch("prism").version})\n" }
    code = { "lib/prism/mine.rb" => "module Prism\n  class Mine\n    private def compact_child_nodes = 1\n  end\nend\n" }
    assert_equal ["method Prism::Mine#compact_child_nodes"], dead(code.merge("Gemfile.lock" => lock.("."))).first
    %w[vendor/prism /nowhere ..].each { |path| assert_empty dead(code.merge("Gemfile.lock" => lock.(path))).first, path }
    vendored = { "Gemfile.lock" => lock.("vendor/prism"), "vendor/prism/lib/prism.rb" => "module Prism\n  Ready = true\nend\n" }
    assert_equal ["method Prism::Mine#compact_child_nodes"], dead(code.merge(vendored)).first
    vendored["vendor/prism/lib/prism.rb"] = "module Prism\n  class Mine\n    def go = compact_child_nodes\n  end\nend\n"
    assert_empty dead(code.merge(vendored)).first
  end

  def test_a_variable_before_a_colon_is_not_a_keyword
    found, = dead("a.rb" => <<~CODE)
      class Ledger
        def run(set) = set ? @odd_total:nil
        private
        attr_writer :odd_total
      end
    CODE
    assert_equal ["method Ledger#odd_total="], found
  end

  def test_declarations_that_only_unused_code_refers_to
    found, = dead("plant.rb" => <<~CODE)
      class Plant
        def grow = odd_root + odd_shared

        private

        ODD_LIMIT = 3
        ODD_LIMITS = [ODD_LIMIT]
        private_constant :ODD_LIMIT, :ODD_LIMITS

        def odd_root = 1
        def odd_shared = 1
        def odd_top = odd_middle(odd_shared)
        def odd_middle(n) = odd_bottom + n
        def odd_bottom = ODD_LIMITS
        def odd_ping = odd_pong
        def odd_pong = odd_ping
        def odd_kept = odd_kept_too # declscope:ignore unreferenced
        def odd_kept_too = 1

        class OddCase
          def run = odd_step
          private def odd_step = 1
        end
        private_constant :OddCase
      end
    CODE
    assert_equal %w[Plant#odd_bottom Plant#odd_middle Plant#odd_ping Plant#odd_pong Plant#odd_top
                    Plant::ODD_LIMIT Plant::ODD_LIMITS Plant::OddCase], found.map { |name| name.split.last }.sort
  end

  def test_what_an_override_of_a_library_uses
    found, = dead("app.rb" => <<~CODE)
      class Server < Vendor::Server
        private
        def handle_odd_request = odd_answer
      end

      def odd_answer = 1
    CODE
    assert_empty found
  end

  def test_variables_that_nothing_reads
    found, = dead("jar.rb" => <<~'CODE', "lid.rb" => <<~CODE)
      class Jar
        SIZES = %w[odd_wide odd_deep]
        @odd_shape = 1
        @@odd_total = 0
        attr_accessor :odd_label

        def initialize(other)
          @odd_first, @odd_second = other
          @odd_label = @odd_shape = @odd_parent = 1
          @odd_count = 0
          @odd_count += 1
          @odd_only_dead = odd_effect
          @odd_macro = @odd_text = 1
          @odd_second
        end

        def memo = @odd_memo ||= 1
        def text = instance_variable_get(:@odd_text)
        odd_reader :odd_macro

        private

        def odd_effect = 1
        def odd_unused = @odd_only_dead
      end

      class Pot
        SIZES.each { |name| attr_reader name }
        def initialize = @odd_wide = 1
      end
    CODE
      class Lid < Jar
        def initialize = @odd_parent = 2
        def parent = @odd_parent
      end
    CODE
    assert_equal %w[Jar#@odd_first Jar#@odd_only_dead Jar#@odd_shape Jar#odd_unused Jar.@odd_shape Jar@@odd_total],
                 found.map { |name| name.split.last }.sort
  end

  # The code and what dead --fix leaves of it.
  REMOVALS = {
    "the first, in the middle, and the last" => ["class Quince\n  private def odd_a = 1\n\n  def go = 1\n\n  private def odd_b\n    2\n  end\n\n  def on = 1\n\n  private def odd_c = 3 # so\nend\n",
                                                 "class Quince\n  def go = 1\n\n  def on = 1\nend\n"],
    "comments above" => ["class Quince\n  def go = 1\n\n  # The others.\n\n  # One.\n  # Two.\n  private def odd_a = 1\n  # rubocop:disable X\n  # It.\n  private def odd_b = 1\n  def on = 1\nend\n",
                         "class Quince\n  def go = 1\n\n  # The others.\n\n  # rubocop:disable X\n  def on = 1\nend\n"],
    "each used by another" => ["class Quince\n  def go = 1\n\n  private\n\n  def odd_a = odd_b\n\n  # It.\n  def odd_b = [odd_c, odd_b]\n\n  def odd_c = 1\nend\n", "class Quince\n  def go = 1\n\n  private\nend\n"],
    "at the top level" => ["# frozen_string_literal: true\ndef odd_a = 1\n\n# It.\nprivate def odd_b = 1\nputs 1\n", "# frozen_string_literal: true\n\nputs 1\n"],
    "on the first line" => ["def odd_a = 1\n\nputs 1\n# end\n", "puts 1\n# end\n"],
    "line ends of Windows" => ["class Quince\r\n  private def odd_a = 1\r\n\r\n  def go = \"\u65E5\"\r\nend\r\n", "class Quince\r\n  def go = \"\u65E5\"\r\nend\r\n"],
    "a class method" => ["class Quince\n  def go = 1\n  private_class_method def self.odd_a = 1\n  class << self\n    private\n    def odd_b = 1\n  end\nend\n",
                         "class Quince\n  def go = 1\n  class << self\n    private\n  end\nend\n"]
  }.freeze
  # What is in a method of a class, and what dead --fix leaves of it.
  ASSIGNED = {
    "literals and other variables" => ["def go(one)\n  @odd = one\n  @odd = [1, nil, { a: true, b: :c }, \"d\", self, 1.5, false, @odd_too, @@odd_three] # so\n  1\nend\n", "def go(one)\n  1\nend\n"],
    "the end of a constructor" => ["def initialize(one)\n  puts one\n\n  @odd = one\nend\n", "def initialize(one)\n  puts one\nend\n"],
    "all of a constructor" => ["def initialize\n  @odd = {}\n\n  @odd_too = nil\nend\n", "def initialize\nend\n"],
    "several between empty lines" => ["def go(one)\n  @odd = 1\n  @odd_too = 2\n\n  puts one\n\n  @odd_three = 1\n  @odd_four = 2\n\n  one\nend\n", "def go(one)\n  puts one\n\n  one\nend\n"],
    "below the first statement" => ["def go(one)\n  puts one\n  @odd = 1\n\n  one\nend\n", "def go(one)\n  puts one\n\n  one\nend\n"],
    "in a class" => ["@@odd = 1\n\ndef go = 1\n", "def go = 1\n"],
    "in an unused method" => ["def go = 1\nprivate def odd\n  @odd = 1\n  2\nend\n", "def go = 1\n"],
    "read in an unused method" => ["def go(one)\n  @odd = one\n  one\nend\nprivate def odd = @odd\n", "def go(one)\n  one\nend\n"]
  }.freeze
  # Assignments that do more than set the variable.
  ASSIGNING = [
    "def go\n  @odd = 1\nend\n", "def go = @odd = 1\n", "def initialize(one) = @odd = one\n", "def go\n  @odd = work\n  1\nend\n", "def go\n  @odd = [work]\n  1\nend\n",
    "def go\n  @odd = Work\n  1\nend\n", "def go(one)\n  @odd = \"\#{one}\"\n  1\nend\n", "def go\n  # It.\n  @odd = 1\n  1\nend\n", "def go\n  @odd = 1; work\nend\n",
    "def go(one)\n  @odd = one\n  Fiddle.call(one)\nend\n", "def go(one)\n  @odd = one\n  FFI.call(one)\nend\n",
    "def go\n  work; @odd = 1\n  1\nend\n", "def go(one)\n  @odd = 1 if one\n  1\nend\n", "def go(one)\n  @odd, two = one\n  two\nend\n",
    "def go\n  @odd = <<~TEXT\n    a\n  TEXT\n  1\nend\n", "def go\n  @odd = 1\n  1\nend\n\ndef on\n  @odd = work\n  1\nend\n"
  ].freeze
  # Unused methods that something around them may need.
  KEPT = [
    "class Quince; private def odd_a = 1; end\n", "class Quince\n  private def odd_a = 1; X = 1\nend\n", "class Quince\n  puts 1; private def odd_a = 1\nend\n",
    "class Quince\n  def odd_a = 1\n  private :odd_a\nend\n", "class Quince\n  private def odd_a = <<~TEXT\n    raise\n  TEXT\nend\n",
    "class Quince\n  sig { void }\n\n  private def odd_a = 1\nend\n", "class Quince\n  override\n  # It.\n  private def odd_a = 1\nend\n",
    "class Quince\n  private def odd_a\n    def go = 1\n  end\nend\n", "class Quince\n  private def odd_a\n    class << self; X = 1; end\n  end\nend\n", "class Quince\n  if X\n    private def odd_a = 1\n  end\nend\n", "class Quince\n  X = 1\n  private def odd_a = odd_b\n  private def odd_b = 1; Y = 1\nend\n"
  ].freeze

  def fixed(files, *args)
    Dir.mktmpdir do |dir|
      files.each { |path, text| File.binwrite(File.join(dir, path), text) }
      out, err, status = Open3.capture3(RbConfig.ruby, EXE, "dead", "--fix", *args, chdir: dir)
      yield out, err, status.exitstatus, files.to_h { |path, _| [path, File.read(File.join(dir, path), encoding: "UTF-8")] }
    end
  end

  def test_fix_deletes_unused_methods
    REMOVALS.each do |name, (code, left)|
      fixed({ "a.rb" => code }) { |out, err, status, files| assert_equal [left, "", 0], [files["a.rb"], out, status], "#{name}: #{err}" }
    end
  end

  def test_fix_keeps_what_the_code_around_may_need
    KEPT[..-2].each { |code| fixed({ "a.rb" => code }) { |out, _, status, files| assert_equal [code, 1, 3], [files["a.rb"], out.lines.size, status] } }
    # What a method that goes uses goes only with it, but may stay without it.
    fixed({ "a.rb" => KEPT.last }) { |out, _, status, files| assert_equal ["class Quince\n  X = 1\n  private def odd_b = 1; Y = 1\nend\n", 1, 3], [files["a.rb"], out.lines.size, status] }
    used = { "a.rb" => "class Quince\n  X = 1\n  private def odd_a = 1\nend\n", "b.rb" => "class Quince\n  Y = 1; private def odd_b = odd_a\nend\n" }
    fixed(used) { |out, _, status, files| assert_equal [used, 2, 3], [files, out.lines.size, status] }
  end

  def test_fix_tells_why_something_stays
    code = <<~CODE
      class Quince
        ODD = 1
        private_constant :ODD
        X = 1; private def odd_a = odd_b
        private def odd_b = 1
        private def odd_c
          def go = 1
        end

        sig { void }
        private def odd_d = 1
        def odd_e = 1
        private :odd_e
        if X
          private def odd_f = 1
        end

        def initialize(one)
          @odd_g = work(one)
          @odd_h = 1; work(one)
          # It.
          @odd_i = 1
          one
        end
        # declscope:ignore unreferenced
        def on = go
      end
    CODE
    native = "class Pear\n  def initialize(one)\n    @odd_j = one\n    FFI.go(one)\n  end\nend\n"
    shares, stores = "it shares a line with other code or defines more", "an assignment does more than store a literal or another variable"
    fixed({ "a.rb" => code, "b.rb" => native }) do |out, _, _, files|
      assert_equal [code, native], files.values
      reasons = out.lines.grep_v(/unused # declscope/).to_h { |line| line.match(/[#:](@?odd\w*)\. Kept, as (.*)$/i).captures }
      assert_equal({ "ODD" => "it is a constant", "odd_a" => shares, "odd_b" => "code that stays uses it", "odd_c" => shares,
                     "odd_d" => "the call above may be about it", "odd_e" => "another call names it", "odd_f" => "it is not a def right in a class, module or file",
                     "@odd_g" => stores, "@odd_h" => "an assignment shares a line with other code", "@odd_i" => "an assignment has a comment above",
                     "@odd_j" => "native code may need the object" }, reasons)
    end
  end

  def test_fix_deletes_assignments_of_unused_variables
    inside = ->(code) { "class Quince\n#{code.gsub(/^(?=.)/, "  ")}end\n" }
    ASSIGNED.each do |name, (code, left)|
      fixed({ "a.rb" => inside.(code) }) { |out, err, status, files| assert_equal [inside.(left), "", 0], [files["a.rb"], out, status], "#{name}: #{err}" }
    end
    ASSIGNING.each { |code| fixed({ "a.rb" => inside.(code) }) { |out, _, status, files| assert_equal [inside.(code), 1, 3], [files["a.rb"], out.lines.size, status] } }
    files = { "a.rb" => inside.("def go(one)\n  @odd = one\n  1\nend\n"), "b.rb" => inside.("def on(one)\n  @odd = one\n  2\nend\n") }
    fixed(files) { |_, _, status, left| assert_equal [0, inside.("def go(one)\n  1\nend\n"), inside.("def on(one)\n  2\nend\n")], [status, *left.values] }
  end

  def test_fix_leaves_an_ignore_that_hides_nothing
    ignore = "class Pear\n  # declscope:ignore unreferenced\n  private def used = 1\n  def go = used\nend\n"
    fixed({ "a.rb" => ignore, "b.rb" => "class Quince\n  private def odd_a = 1\n  def go = 1\nend\n" }) do |out, _, status, files|
      assert_equal [1, 3, { "a.rb" => ignore, "b.rb" => "class Quince\n  def go = 1\nend\n" }], [out.lines.size, status, files]
    end
  end

  def test_fix_needs_to_know_the_gems
    code = { "a.rb" => "class Quince\n  private def odd_a = 1\n  def go = 1\nend\n" }
    %w[Gemfile gems.rb quince.gemspec].each do |name|
      fixed(code.merge(name => "")) do |out, err, status, files|
        assert_equal ["", "declscope: dead --fix needs a Gemfile.lock, as a gem may use what is listed\n", 2, code["a.rb"]], [out, err, status, files["a.rb"]]
      end
    end
    fixed(code.merge("Gemfile" => "", "Gemfile.lock" => "GEM\n  specs:\n")) { |_, _, status, files| assert_equal [0, "class Quince\n  def go = 1\nend\n"], [status, files["a.rb"]] }
  end

  def test_methods_that_rdoc_shows
    code = "class Quince\n  private\n\n  def odd_a # :doc:\n  end\n\n  def odd_b(one) # It. :doc:\n  end\n\n  def odd_c # :nodoc:\n  end\n\n  def odd_d\n    # :doc:\n  end\nend\n"
    assert_equal ["method Quince#odd_c", "method Quince#odd_d"], dead("a.rb" => code).first
  end

  def test_formats_tell_what_fix_would_delete
    code = "class Quince\n  def go = 1\n\n  # It.\n  private def odd_a = 1\n  private def odd_b = 2; X = 1\nend\n"
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "a.rb"), code)
      run = ->(format) { JSON.parse(Open3.capture2(RbConfig.ruby, EXE, "dead", "--format", format, chdir: dir, err: File::NULL).first) }
      assert_equal [true, false], run.("json")["findings"].map { |finding| finding["fix"] }
      range = { "start" => { "line" => 4, "column" => 1 }, "end" => { "line" => 6, "column" => 1 } }
      assert_equal [[{ "range" => range, "text" => "" }], nil], run.("rdjson")["diagnostics"].map { |finding| finding["suggestions"] }
      assert_equal code, File.read(File.join(dir, "a.rb"))
      File.write(File.join(dir, "Gemfile"), "")
      assert_equal [false, false], run.("json")["findings"].map { |finding| finding["fix"] }
    end
  end

  def test_what_a_gem_defines_at_the_top_level
    code = "def odd_a = 1\n"
    files = { "quince.gemspec" => "", "lib/quince.rb" => code, "gems/pear/pear.gemspec" => "", "gems/pear/lib/pear.rb" => "def odd_b = 1\n", "test/lib/helper.rb" => "def odd_c = 1\n",
              "gems/pear/lib/core.rb" => "class Core\n  private def odd_d = 1\nend\n" }
    assert_equal ["method Core#odd_d", "method Object#odd_c"], dead(files).first.sort
  end

  def test_nothing_goes_when_the_rest_would_change
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "a.rb"), "class Quince\n  private def odd_a = 1\n  def go = 1\nend\n")
      analysis = Declscope::Analysis.new(Declscope::Project.new(root: File.realpath(dir)), dead: true)
      count = -> { analysis.diagnostics.tap { |found| analysis.remove(found) }.sum { |finding| finding.edits.size } }
      assert_equal 1, count.call
      assert_equal 0, analysis.stub(:applied, analysis) { count.call }
      assert_equal 0, analysis.stub(:applied, ->(_) { raise Declscope::Error }) { count.call }
    end
  end

  def test_a_file_whose_rest_would_change_keeps_no_other_from_a_fix
    Dir.mktmpdir do |dir|
      { "a.rb" => "class Quince < Pear\n  private def odd_a = odd_b\n  def go = 1\nend\n", "b.rb" => "class Pear\n  private def odd_b = 1\n  private def odd_c = 1\nend\n" }
        .each { |path, code| File.write(File.join(dir, path), code) }
      analysis = Declscope::Analysis.new(Declscope::Project.new(root: File.realpath(dir)), dead: true)
      applied = analysis.method(:applied)
      emptied = ->(changes) { applied.call(changes.to_h { |file, text| [file, file.path == "a.rb" ? "" : text] }) }
      found = analysis.diagnostics
      kept = analysis.stub(:applied, emptied) { analysis.remove(found) }
      assert_equal({ "odd_a" => "without it other declarations would change", "odd_b" => "code that stays uses it" }, kept.to_h { |finding, reason| [finding.subject.decl.name, reason] })
      # What odd_a uses stays with it.
      assert_equal %w[odd_c], found.reject { |finding| finding.edits.empty? }.map { |finding| finding.subject.decl.name }
    end
  end

  def test_a_method_that_defines_more_keeps_no_other_from_a_fix
    ["def go = 1", "class << self; X = 1; end"].each do |inner|
      code = "class Quince\n  private def odd_a\n    #{inner}\n  end\n%send\n"
      fixed({ "a.rb" => code % "\n  private def odd_b = 1\n" }) { |out, _, _, files| assert_equal [1, code % ""], [out.lines.size, files["a.rb"]] }
    end
  end

  def test_help_tells_what_fix_does
    help = ->(*args) { Open3.capture2(RbConfig.ruby, EXE, *args, "--help").first[/--fix +(.*)/, 1] }
    assert_equal ["Delete unused methods and variables", "Apply safe fixes"], [help.call("dead"), help.call("check")]
  end

  def test_a_preview_of_what_goes
    code = "class Quince\n  def go = 1\n\n  # It.\n  private def odd_a = 1\nend\n"
    fixed({ "a.rb" => code }, "--diff") do |out, _, status, files|
      assert_equal [code, 0], [files["a.rb"], status]
      assert_equal "--- a/a.rb\n+++ b/a.rb\n@@ -1,6 +1,3 @@\n class Quince\n   def go = 1\n-\n-  # It.\n-  private def odd_a = 1\n end\n", out
    end
  end

  def test_what_an_assignment_reads_itself
    found, = dead("a.rb" => "class A\n  def go = @odd_users ||= 1\n  private def odd_lost = p(@odd_users)\nend\n")
    assert_equal ["method A#odd_lost"], found
    found, = dead("a.rb" => "class A\n  private def odd_lost = p(@odd_users)\n  def go = @odd_users ||= 1\nend\n")
    assert_equal ["method A#odd_lost"], found
  end

  def test_a_method_that_calls_super
    found, = dead("a.rb" => "class A\n  private def odd_over = super\n  private def odd_plain = 1\nend\n")
    assert_equal ["method A#odd_plain"], found
  end

  def test_a_superclass_that_only_running_tells
    found, err = dead("a.rb" => "class A < pick(:base)\n  private def odd_unused = 1\nend\n")
    assert_equal [[], true], [found, err.include?("left out 1 declaration")]
  end

  def test_a_variable_that_a_macro_of_a_related_class_names
    base = "class Base\n  pattr_initialize [:payload, :token]\n  def go = payload\nend\n"
    child = "class Child < Base\n  def make = (@payload = 1)\nend\n"
    assert_empty dead("base.rb" => base, "child.rb" => child).first
    assert_equal ['ivar Child#@payload'], dead("base.rb" => base, "child.rb" => child.sub(" < Base", "")).first
  end

  def test_names_beyond_ascii
    code = "class Order\n  def go = @金額 = 1\n  private\n  def 合計_税込 = 1\nend\n"
    assert_equal ['ivar Order#@金額', "method Order#合計_税込"], dead("order.rb" => code, "b.rb" => "S = '合計_税込額'\n").first.sort
    ["X.send('合計_税込')", "S = 'a 合計_税込 b'", 'S = "合計_#{x}"', 'S = "#{x}_税込"'].each do |use|
      assert_equal ['ivar Order#@金額'], dead("order.rb" => code, "b.rb" => "#{use}\n").first, use
    end
    assert_equal ["method Order#合計_税込"], dead("order.rb" => code, "b.rb" => "S = :@金額\n").first
  end

  def test_names_in_strings_of_extensions
    found, = dead("lib/base.rb" => <<~CODE, "ext/base/base.c" => <<~CODE)
      class Base
        def initialize = (@odd_pins, @odd_spare = [], [])
        private
        def odd_notify = 1
        def odd_quiet = 1
      end
    CODE
      static VALUE odd_quiet(VALUE self) {
        rb_ary_push(rb_iv_get(self, "@odd_pins"), Qnil); /* odd_quiet */
        return rb_funcall(self, rb_intern("odd_notify"), 0);
      }
    CODE
    assert_equal ["ivar Base\#@odd_spare", "method Base#odd_quiet"], found.sort
  end

  def test_an_ignore_that_hides_nothing
    found, = dead("a.rb" => <<~CODE)
      class A
        def run = helper
        private
        def helper = 1 # declscope:ignore unreferenced
      end
    CODE
    assert_equal [nil], found
  end
end

class UnreferencedTest < Minitest::Test
  # The text, the names to look for and what it has of them. A label sets an attribute.
  WORDS = {
    "work; self.work = 1; @work; @@work; $work; workshop; rework; work2" => { "work" => 2, "@work" => 1, "@@work" => 1, "work=" => 0 },
    "go? if go! || go" => { "go?" => 1, "go!" => 1, "go" => 1 },
    "x.size = 1; x.size=2; x.size" => { "size" => 2, "size=" => 1 },
    "y.size = 1; y.size=2; y.size" => { "size" => 3 },
    "with(depth: 1)" => { "depth=" => Float::INFINITY },
    "def size=(n); end" => { "size=" => 1, "size" => 0 },
    "with(size: 1, name: 2)" => { "size" => 1, "size=" => Float::INFINITY, "depth=" => 0 },
    "size::Name; :size; @size:" => { "size=" => 0, "size" => 2 },
    "\u5408\u8A08; \u5408\u8A08\u984D" => { "\u5408\u8A08" => 1 }
  }.freeze

  def words(text, names)
    Declscope::Unreferenced::Words.new(names.to_set(&:b)).tap { |words| words.read(text) }
  end

  def test_the_words_of_a_text
    WORDS.each do |text, counts|
      many = (1..90).map { |i| "other_name_#{i}" }
      [[], many].each do |more|
        found = words(text, counts.keys + more)
        assert_equal counts, counts.to_h { |name, _| [name, found.count(name.b)] }, text
      end
    end
  end

  def test_names_built_from_parts
    built = ->(text, *names) { words(text, names).then { |found| names.map { |name| found.built?(name) } } }
    assert_equal [true, true, false, false], built.call('"visit_#{x}"', "visit_leaf", "@visit_leaf", "visit", "revisit_leaf")
    assert_equal [true, false], built.call("'visit_' + x", "visit_leaf", "visitor")
    assert_equal [true, false], built.call('"#{x}_leaf"', "visit_leaf", "visit_leafs")
    assert_equal [true, true, false], built.call('x + "_leaf?"', "a_leaf?", "@a_leaf?", "a_leaf")
    # Two characters say nothing, and digits start no name.
    assert_equal [false, true, true], built.call('"a_#{x}" "ab_#{x}" "12cd_#{x}"', "a_leaf", "ab_leaf", "cd_leaf")
    assert_equal [false], built.call("", "work")
    assert_equal [true, false], built.call('visit_#{x}', "visit_leaf", "isit_leaf")
  end

  def test_the_words_and_modules_of_installed_code
    Dir.mktmpdir do |dir|
      path = File.join(dir, "a.rb")
      File.write(path, <<~CODE)
        module Outer
          class Inner::Deep < Base
            attr_reader :seen,
                        :found
          end

          class ::Top
          end
          x = class_name; "in class Quoted"
        end
        class Last; end
        attr_accessor :kept
        attr_writer :lost
      CODE
      ask = ->(*names, at: dir) { Declscope::Unreferenced.installed([at]) { names.to_set(&:b) } }
      Declscope::Packs.stub(:installed, [path]) do
        found, modules = ask.call("@seen", "@found", "@kept", "@lost", "class_name")
        assert_equal [1, 1, 1, 0, 1], ["@seen", "@found", "@kept", "@lost", "class_name"].map { |name| found.count(name) }
        assert_equal %w[Deep Inner::Deep Last Outer Outer::Inner::Deep Outer::Top Top], modules.sort
        # The code is not read again, except for a name that was not asked for.
        File.write(path, "module M\n class N; end\nend\nclass_name; class_name; other_name")
        both = ask.call("class_name", "other_name")
        assert_equal [1, 1], both.first.then { |words| %w[class_name other_name].map { |name| words.count(name) } }
        assert_equal [0, 1], %w[third_name class_name].map { |name| ask.call(name).first.count(name) }
        told = nil
        Declscope::Unreferenced.installed([dir]) { |known| (told = known) && Set.new }
        assert_equal [modules, modules], [both.last, told]
        assert_equal %w[M M::N N], ask.call("other_name", at: "other").last.sort
        { " module M\n  class N; end\n end\n class P; end" => %w[M M::N N P], "module M; end\nclass P; end" => %w[M P],
          "#class Quoted\nmodule M\n class N; end\nend" => %w[M M::N N] }.each_with_index do |(code, names), i|
          File.write(path, code)
          assert_equal names, ask.call("work", at: i.to_s).last.sort, code
        end
      end
    end
  end

  def test_a_name_of_a_gem_that_an_edit_brings
    Dir.mktmpdir do |dir|
      code = "class Quince < Prism::Visitor\n  private def spare = 1\nend\n"
      { "Gemfile" => "", "Gemfile.lock" => "GEM\n  specs:\n    prism (#{Prism::VERSION})\n", "a.rb" => code }.each { |name, text| File.write(File.join(dir, name), text) }
      workspace = Declscope::Workspace.new(root: dir)
      found = -> { workspace.analysis.dead.map { |finding| finding.subject.key } }
      assert_equal ["Quince#spare"], found.call
      workspace.open("a.rb", code.sub("spare", "compact_child_nodes"))
      assert_empty found.call
      workspace.open("a.rb", code.sub("spare", "sparer"))
      assert_equal ["Quince#sparer"], found.call
    end
  end

  def test_only_changed_files_are_read_again
    file = ->(text) { Struct.new(:content).new(text) }
    a, b, c = file.call("work; rest"), file.call("work"), file.call("work; rest; last")
    count = lambda do |sources, *names|
      found = Declscope::Unreferenced.mentioned(sources, names.to_set)
      names.map { |name| found.count(name) }
    end
    assert_equal [2, 1], count.call([a, b], "work", "rest")
    assert_equal [2, 2], count.call([a, c], "work", "rest")
    assert_equal [2, 1], count.call([a, c], "work", "last")
    assert_equal [2, 2, 1], count.call([a, c], "work", "rest", "last")
    d, e = file.call("work; later"), file.call("work; later")
    assert_equal [2], count.call([d, e], "work")
    assert_equal [2, 2], count.call([d, e], "work", "later")
    assert_equal [0], count.call([b], "other")
  end
end
