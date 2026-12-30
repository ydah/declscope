require "minitest/autorun"
require "minitest/mock"
require "tmpdir"
require "declscope"
require "declscope/workspace"

class RenameTest < Minitest::Test
  def changes(code, test: "", other: "")
    Dir.mktmpdir do |root|
      File.write(File.join(root, ".declscope.yaml"), "rules: {naming: {qualify: always, fix: true}}")
      File.write(File.join(root, "cache.rb"), code)
      File.write(File.join(root, "client_spec.rb"), test)
      File.write(File.join(root, "other.rb"), other)
      analysis = Declscope::Analysis.new(Declscope::Project.new(root:, tests: false))
      analysis.verify
      return Declscope::Fix.changes(analysis.diagnostics).values
    end
  end

  def test_excluded_test_prevents_rename
    assert_empty changes("class Client; private def read = 1; end", test: "Client.new.send(:read)")
  end

  # Each kind of declaration is renamed alone, and stays where other code has one of these.
  def test_a_public_method_is_not_renamed_automatically
    code = "class Client\n  def go = read\n  %s def read = 1\nend\n"
    { "private" => 1, "public" => 0 }.each do |visibility, count|
      found = lambda do |root|
        File.write(File.join(root, ".declscope.yaml"), "rules: {naming: {qualify: always, fix: true, public: true}}")
        File.write(File.join(root, "cache.rb"), format(code, visibility))
        Declscope::Analysis.new(Declscope::Project.new(root:)).diagnostics.find { |d| d.message.include?("Client#read") }
      end
      assert_equal count, Dir.mktmpdir(&found).edits.size.clamp(0, 1), visibility
    end
  end

  def test_a_writer_is_written_in_two_ways
    code = "class Client\n  def go = send(:value=, 1)\n  private def value=(number)\n    number\n  end\nend\n"
    assert_empty changes(code)
    assert_kind_of Hash, rename("value=", "size", "client.rb" => code)
    assert_equal "it is written in another form somewhere", rename("value=", "size", "client.rb" => code.sub("send(:value=, 1)", "self.value = 1"))
  end

  def test_edits_that_touch_and_edits_that_overlap
    file = Struct.new(:path, :content).new("a.rb", "abc")
    merge = ->(*edits) { Declscope::Fix.merge(edits.map { |edit| Declscope::Edit.new(file, *edit) })[file] }
    assert_equal "xyc", merge.call([0, 1, "x"], [1, 2, "y"])
    assert_equal "abz", merge.call([2, 3, "z"])
    assert_match(/overlapping edits in a.rb/, assert_raises(Declscope::Error) { merge.call([0, 2, "x"], [1, 3, "y"]) }.message)
  end

  def test_what_prevents_an_automatic_rename
    method = "class Client\n  def go = read\n\n  private\n\n  def read = 1\nend\n"
    limit = "class Client\n  LIMIT = 1\n  private_constant :LIMIT\n  def go = LIMIT\nend\n"
    mixin = method.sub("class", "module")
    seen = "module Client\n  def go = @seen = 1\nend\nclass User\n  include Client\n  def run = @seen\nend\n"
    {
      [method, "read", "cache_read"] => ["def run(other) = other.cache_read\n", "class Other\n  def run = cache_read\nend\n", "class Other < Client\n  public :read\nend\n",
                                         "class Other\n  before_save { read }\nend\n", "class Client\n  def run(name) = send(\"cache\#{name}\")\nend\n"],
      [limit, "LIMIT", "CACHE_LIMIT"] => ["CACHE_LIMIT = 2\n", "class Other\n  LIMIT = 2\nend\n"],
      [mixin, "read", "cache_read"] => ["class Other\n  def run = read\nend\n", "class Other\n  def run = read\n  private def read = 2\nend\n"]
    }.each do |(code, old, new), others|
      used = "class Used; include Client; end\n" if code == mixin
      assert_equal [code.gsub(old, new)], changes(code, other: used.to_s), old
      others.each { |other| assert_empty changes(code, other:), other }
    end
    assert_includes changes(seen).join, "@cache_seen"
    [seen.sub("\nend", "\n  def self.go = @seen = 2\nend"), method.gsub("read", "puts"), limit.sub("= 1", "= Struct.new(:a) { def b = 1 }")].each do |code|
      refute_match(/cache_/i, changes(code).join, code)
    end
  end

  def test_what_ruby_calls_by_its_name_keeps_it
    code = "class Client%s\n  def go = [%s]\n  private def %s = 1\nend\n"
    { ["", "to_str"] => false, ["", "message"] => true, [" < StandardError", "message"] => false, ["", "step"] => true }.each do |(base, name), renamed|
      source = format(code, base, name, name)
      assert_equal (renamed ? [source.gsub(name, "cache_#{name}")] : []), changes(source), [base, name]
      result = rename(name, "other", "client.rb" => source)
      renamed ? assert_kind_of(Hash, result) : assert_equal("Ruby itself calls #{name}", result)
    end
  end

  def test_no_other_name_is_asked_of_what_ruby_calls
    found = Dir.mktmpdir do |root|
      File.write(File.join(root, ".declscope.yaml"), "rules: {naming: {qualify: always}}")
      File.write(File.join(root, "cache.rb"), "class Client\n  def go = [to_str, step]\n  private def to_str = 1\n  private def step = 1\nend\n")
      Declscope::Analysis.new(Declscope::Project.new(root:)).diagnostics.map(&:message)
    end
    assert_equal ['method Client#step does not include namespace "cache"'], found
  end

  def test_a_method_called_from_a_pattern_in_a_string_is_not_renamed
    code = <<~CODE
      class Client
        PATTERN = <<~TEXT
          (send _ #known? $_)
        TEXT
        def read = known?(1)
        private def known?(x) = x
      end
    CODE
    assert_empty changes(code)
  end

  def test_a_method_that_code_in_a_string_names_is_not_renamed
    code = "class Client\n  def read = known?(1)\n\n  private\n\n  def known?(x) = x\nend\n"
    other = "Other.class_eval <<~CODE\n  def go(client, clients) = %s\nCODE\n"
    ["client.send(:known?, 1)", "clients.map(&:known?)", "client.known?(1)"].each do |call|
      assert_kind_of String, rename("known?", "seen?", "client.rb" => code, "other.rb" => format(other, call)), call
    end
    assert_kind_of Hash, rename("known?", "seen?", "client.rb" => code, "other.rb" => format(other, "client.read"))
  end

  def test_a_declaration_that_other_code_names_out_of_sight_is_not_renamed
    code = "class Client\n  LIMIT = 3\n  private_constant :LIMIT\n\n  def read = [known(1), @seen, LIMIT]\n\n  private\n\n  def known(x) = @seen = x\nend\n"
    { "known" => ["Client.new.instance_eval 'known(1)'", "Client.class_eval <<~CODE\n  def \#{name} = known(1)\nCODE", "eval 'x = known + 1', binding"],
      "LIMIT" => ["'Client::LIMIT'.constantize", "stub_const('Client::LIMIT', 4)", "Client.class_eval 'x = LIMIT + 1'",
                  "class Sub < Client\n  def limit = self.class::LIMIT\nend"],
      "@seen" => ["assert_equal 1, assigns(:seen)"] }.each do |name, uses|
      new = { "known" => "found", "LIMIT" => "BOUND", "@seen" => "@found" }.fetch(name)
      assert_kind_of Hash, rename(name, new, "client.rb" => code, "other.rb" => "puts 'the known LIMIT, seen'\n")
      uses.each { |use| assert_kind_of String, rename(name, new, "client.rb" => code, "other.rb" => "#{use}\n"), use }
    end
  end

  def test_names_beyond_ascii
    code = "class Order < Base::Unknown\n  def initialize = @金額 = 1\n  def total = @金額\nend\n"
    assert_equal code.gsub("金額", "総額"), rename("@金額", "@総額", "order.rb" => code)["order.rb"]
    { "show.html.erb" => "<%= @金額 %>", "a.rb" => "'x(@金額)'", "b.rb" => "Order.class_eval 'f(@金額)'" }.each do |path, text|
      assert_kind_of String, rename("@金額", "@総額", "order.rb" => code, path => text), path
    end
  end

  def test_uses_in_methods_that_an_object_defines_on_itself
    code = "class Client\n  def read = 1\n\n  private def known = 1\nend\n"
    own = "class Sub < Client\n  def go\n    def self.run = known\n    run\n  end\nend\n"
    assert_includes rename("known", "found", "client.rb" => code, "sub.rb" => own).values.join, "def self.run = found"
    opened = "class Sub < Client\n  def go\n    class << self\n      def run = known\n    end\n  end\nend\n"
    assert_kind_of String, rename("known", "found", "client.rb" => code, "sub.rb" => opened)
  end

  def test_a_constant_in_a_block_is_the_one_of_the_modules_around_it
    code = "class Client\n  LIMIT = 3\n  private_constant :LIMIT\n  def read = LIMIT\nend\n"
    block = "class Sub < Client\n  scope :few, -> { limit(LIMIT) }\n  sig { returns(LIMIT) }\nend\n"
    assert_equal 2, rename("LIMIT", "BOUND", "client.rb" => code, "sub.rb" => block).values.join.scan(/\(BOUND\)/).size
  end

  def test_a_variable_that_module_functions_share_with_the_module_is_not_renamed
    [["module_function", "def read(key) = @seen[key]"], ["", "def read(key) = @seen[key]\n  module_function :read"],
     ["", "module_function def read(key) = @seen[key]"], ["extend self", "def read(key) = @seen[key]"]].each do |first, read|
      code = "module Client\n  #{first}\n  @seen = {}\n  #{read}\nend\n"
      assert_empty changes(code).reject { |text| text.scan(/@\w*seen/).uniq.one? }, code
      result = rename("@seen", "@known", "client.rb" => code)
      assert_includes [code.gsub("@seen", "@known"), nil], result.is_a?(Hash) ? result["client.rb"] : nil, code
    end
  end

  def test_variable_rename
    code = <<~CODE
      class Client
        def initialize
          @value = 1
        end
        def read = @value + instance_variable_get(:@value)
      end
    CODE
    assert_equal [code.gsub("@value", "@cache_value")], changes(code)
  end

  def test_rename_of_a_variable_that_calls_name
    code = <<~CODE
      class Client
        def_delegators :@value, :size, :first
        def initialize = @value = []
        def set? = instance_variable_defined?(:@value)
        def clear = remove_instance_variable(:@value)
      end
    CODE
    assert_equal [code.gsub("@value", "@cache_value")], changes(code)
  end

  def test_constant_rename
    code = <<~CODE
      class Client
        LIMIT = 3
        private_constant :LIMIT
        def read = LIMIT
      end
    CODE
    assert_equal [code.gsub("LIMIT", "CACHE_LIMIT")], changes(code)
  end

  def test_fix_of_a_name_beyond_ascii
    code = "class Client\n  def read = 合計?\n  private def 合計? = 1\nend\n"
    assert_equal [code.gsub("合計?", "cache_合計?")], changes(code)
  end

  def test_do_not_rename_an_implicit_attribute
    assert_empty changes("class Client; attr_reader :value; def initialize; @value = 1; end; end")
  end

  # The files after renaming the declaration of old, or the reason for refusing.
  def rename(old, new, files)
    Dir.mktmpdir do |root|
      files.each { |path, code| File.write(File.join(root, path), code) }
      analysis = Declscope::Workspace.new(root:).analysis
      site = analysis.sites.find { |s| s.decl.name == old }
      edited = Declscope::Fix.merge(analysis.rename(site, new)).to_h { |file, text| [file.path, text] }
      return files.merge(edited)
    rescue ArgumentError => e
      return e.message.sub(/.*?: /, "")
    end
  end

  # The places to check before a rename leave out what is known to refer to the declaration.
  def test_which_places_may_refer_to_a_declaration
    places = lambda do |name, code|
      Dir.mktmpdir do |root|
        File.write(File.join(root, "a.rb"), code)
        index = Declscope::Workspace.new(root:).analysis.index
        index.suspects(index.declarations.find { |decl| decl.name == name }).to_a
      end
    end
    code = "class A\n  def go = [work, %s]\n  private\n  def work = @seen = 1\n  def read = @seen\nend\n"
    assert_empty places.call("work", format(code, "1"))
    assert_equal ["a.rb:7", "a.rb:9"], places.call("work", "#{format(code, "1")}x = 'work'\ny = 'at work'\nz = :work\n")
    assert_equal ["a.rb:8"], places.call("work", "#{format(code, "1")}y = 'rest'\nrun('do; work; end; x.work')\n")
    assert_equal ["a.rb:7", "a.rb:8", "a.rb:9"], places.call("@seen", "#{format(code, "1")}x = :@seen\nB = Class.new { def a = @seen }\nClass.new { def a = @seen = 1 }\nC = Class.new { def a = @seen = 1 }\n")
    # Two letters before the underscore are enough to know what a name was built from.
    built = ->(name) { places.call(name, "class A\n  private def #{name} = 1\nend\nB.send(\"\#{x}_#{name[/_.*/]}\")\nB.send(\"#{name[/.*_/]}\#{x}\")\n") }
    assert_equal [["a.rb:5"], []], [built.call("go_far"), built.call("x_far")]
  end

  # The last check, for what no rule foresaw.
  def test_a_rename_that_changes_what_other_code_refers_to_is_refused
    Dir.mktmpdir do |root|
      File.write(File.join(root, "a.rb"), "class A\n  def go = [work, rest]\n  private def work = 1\n  private def rest = 2\nend\n")
      analysis = Declscope::Workspace.new(root:).analysis
      site = analysis.sites.find { |s| s.decl.name == "work" }
      analysis.index.stub(:rename_obstacle, nil) do
        assert_match(/other code would refer to something else/, assert_raises(ArgumentError) { analysis.rename(site, "rest") }.message)
        assert_equal 2, analysis.rename(site, "task").size
      end
    end
  end

  def test_a_method_reached_through_super_or_named_as_those_of_a_class
    source = "class A < Gone\n  def go = work\n  private def work = super\n  def self.run = make\n  private_class_method def self.make = 1\nend\n"
    assert_match(/it is defined|super|out of sight|may also/, rename("work", "tidy", "a.rb" => source))
    assert_equal "Ruby defines allocate for every object", rename("make", "allocate", "a.rb" => source)
    assert_kind_of Hash, rename("make", "tidy", "a.rb" => source)
  end

  def test_a_requested_rename_changes_every_reference
    files = {
      "a.rb" => <<~CODE,
        class A
          LIMIT = 3
          private_constant :LIMIT
          def LIMIT.name = "limit"
          def initialize = @seen = 0
          def run = work(LIMIT)
          def again = @seen += 1
          def open = class << @seen; self; end
          private
          def work(x) = x + @seen
          alias other work
        end
      CODE
      "b.rb" => "class B < A\n  def go = method(:work).call(@seen)\nend\n",
      "c.rb" => "class C\n  def work = @seen = 1\nend\n"
    }
    { "work" => "tidy!", "@seen" => "@count", "LIMIT" => "MAX" }.each do |old, new|
      expected = files.to_h { |path, code| [path, path == "c.rb" ? code : code.gsub(old, new)] }
      assert_equal expected, rename(old, new, files)
    end
  end

  def test_a_variable_behind_an_accessor_defined_elsewhere_is_not_renamed
    { "singleton_class.attr_accessor :level" => "@level", "mattr_accessor :level" => "@@level",
      "cattr_reader :level" => "@@level", "attr_internal :level" => "@_level" }.each do |macro, name|
      files = { "a.rb" => "class A\n  #{name} = 1\n  #{macro}\nend\n" }
      assert_kind_of String, rename(name, name.sub("level", "depth"), files), macro
    end
    files = { "a.rb" => "class A\n  def run = @level = 1\nend\n", "b.rb" => "A.send(:attr_reader, :level)\n" }
    assert_match(/b.rb may also refer to it/, rename("@level", "@depth", files))
  end

  def test_a_variable_in_a_method_defined_on_an_unknown_class_is_not_renamed
    ["module Part\n  def build = define_method(:go) { @seen }\nend\n", "A.define_method(:go) { @seen }\n"].each do |code|
      files = { "a.rb" => "class A\n  def initialize = @seen = 1\nend\n", "b.rb" => code }
      assert_match(/b.rb:\d may also refer to it/, rename("@seen", "@count", files), code)
    end
    files = { "a.rb" => "class A\n  def initialize = @seen = 1\n  def self.build = define_method(:go) { @seen }\nend\n" }
    assert_equal files.transform_values { |code| code.gsub("@seen", "@count") }, rename("@seen", "@count", files)
  end

  def test_a_class_variable_of_a_mixin_or_a_superclass
    ["class A < Base", "class A\n  include Part", "class A\n  prepend Part"].each do |head|
      files = { "base.rb" => "#{head.include?("<") ? "class Base" : "module Part"}\n  @@seen = 1\nend\n", "a.rb" => "#{head}\n  def go = @@seen\nend\n" }
      assert_equal files.transform_values { |code| code.gsub("@@seen", "@@count") }, rename("@@seen", "@@count", files), head
    end
    files = { "part.rb" => "module Part\n  def go = @@seen\nend\n", "a.rb" => "class A\n  include Part\n  @@seen = 1\nend\n" }
    assert_equal files["part.rb"], rename("@@seen", "@@count", files)["part.rb"]
  end

  def test_a_member_of_a_mixin_that_an_unknown_object_takes
    { "method" => ["private def check = 1", "check", "verify"], "constant" => ["LIMIT = 1\n  private_constant :LIMIT", "LIMIT", "BOUND"] }.each_value do |decl, old, new|
      ["def initialize = extend(Part)", "include(*[Part])", "def self.build = new.tap { |o| o.extend(Part) }", "include const_get(:Part)"].each do |take|
        files = { "part.rb" => "module Part\n  #{decl}\nend\n", "a.rb" => "class A\n  #{take}\n  def go = #{old}\nend\n", "b.rb" => "class B\n  include Part\nend\n" }
        assert_kind_of String, rename(old, new, take.include?("const_get") ? files.except("b.rb") : files), take
      end
    end
  end

  def test_a_method_whose_visibility_a_subclass_changes
    ["public :check", "private :check", "public(*%i[check])"].each do |line|
      files = { "a.rb" => "class A\n  private def check = 1\nend\n", "b.rb" => "class B < A\n  #{line}\nend\n" }
      assert_match(/B gives it a visibility of its own/, rename("check", "verify", files), line)
    end
  end

  def test_a_method_that_a_block_of_a_class_method_calls
    files = { "a.rb" => "class A\n  def self.build = before_save { check }\n  private def check = 1\nend\n" }
    assert_equal files.transform_values { |code| code.gsub("check", "verify") }, rename("check", "verify", files)
    files = { "a.rb" => "class A\n  def self.build = widget(-> { check })\n  private def check = 1\nend\n" }
    assert_match(/a.rb:2 may also refer to it/, rename("check", "verify", files))
  end

  def test_a_method_that_nothing_seen_calls
    files = { "a.rb" => "class A < Step\n  model :board\n  private def fetch_board = 1\nend\n" }
    assert_match(/nothing here refers to it/, rename("fetch_board", "find", files))
    files["step.rb"] = "class Step\n  def self.model(name) = steps << Model.new(:\"fetch_\#{name}\")\nend\n"
    assert_match(/step.rb:2 may also refer to it/, rename("fetch_board", "find", files))
    files["a.rb"] = files["a.rb"].sub("model :board", "def go = fetch_board")
    assert_kind_of Hash, rename("fetch_board", "find", files)
    build_from = "class A\n  private def visit_node = 1\nend\nclass B\n  def go(a) = a.send('visit_' + kind)\nend\n"
    assert_match(/a.rb:5 may also refer to it/, rename("visit_node", "find", { "a.rb" => build_from }))
  end

  def test_a_class_method_that_a_block_of_an_instance_calls
    files = { "a.rb" => "class A\n  def go = on_class { check }\n  def self.check = 1\n  private_class_method :check\nend\n" }
    assert_match(/a.rb:2 may also refer to it/, rename("check", "verify", files))
    files["a.rb"] = files["a.rb"].sub("class A", "class B < A\n  def go = on_class { check }\nend\nclass A").sub(/(?<=class A\n)  def go.*\n/, "")
    assert_match(/a.rb:2 may also refer to it/, rename("check", "verify", files))
  end

  def test_a_method_that_a_block_of_a_mixin_calls
    rename_in = lambda do |body|
      files = { "a.rb" => "module Checks\n  #{body}\nend\n", "b.rb" => "class A\n  include Checks\n  private def check = 1\nend\n" }
      [files, rename("check", "verify", files)]
    end
    ["included do\n    before_save { check }\n  end", "included do\n    define_method(:go) { check }\n  end",
     "def self.included(base) = base.before_save { check }",
     "def self.included(base)\n    base.class_eval { before_save -> { check } }\n  end"].each do |body|
      files, renamed = rename_in.(body)
      assert_equal files.transform_values { |code| code.gsub(/\bcheck\b/, "verify") }, renamed, body
    end
    ["class_methods do\n    def go = before_save { check }\n  end", "module ClassMethods\n    def go = before_save { check }\n  end"].each do |body|
      assert_match(/a.rb:3 may also refer to it/, rename_in.(body).last, body)
    end
  end

  def test_a_method_that_a_mixin_of_unknown_classes_may_override_is_not_renamed
    files = {
      "a.rb" => "class A\n  def run = work\n  private def work = 1\nend\n",
      "b.rb" => "module Quiet\n  private def work = nil\nend\n",
      "c.rb" => "def quiet(a)\n  class << a\n    prepend Quiet\n  end\nend\n"
    }
    assert_match(/b.rb:2 may also refer to it/, rename("work", "tidy", files))
    assert_match(/a.rb:3 may also refer to it/, rename("work", "tidy", files.transform_keys("b.rb" => "0.rb")))
  end

  def test_a_variable_that_code_without_its_own_reads_is_not_renamed
    source = "class A\n  def initialize = @seen = 1\n  def go(rule) = instance_exec(&rule)\n  def mix = singleton_class.prepend(Extra)\nend\n"
    rule = "class Rule\n  def self.build = proc { @seen }\nend\n"
    [rule, "module Extra\n  def show = @seen\nend\n"].each do |code|
      assert_match(/b.rb:2 may also refer to it/, rename("@seen", "@count", "a.rb" => source, "b.rb" => code))
    end
    own = rule.sub("  def ", "  @seen = 2\n  def ")
    assert_kind_of Hash, rename("@seen", "@count", "a.rb" => source, "b.rb" => own)
  end

  def test_a_name_in_the_code_of_a_string_is_not_renamed
    source = "class A\n  def initialize = @seen = work\n  private def work = 1\nend\n"
    refused = ->(old, new, text) { assert_match(/b.rb:\d may also refer to it/, rename(old, new, "a.rb" => source, "b.rb" => "run(<<~RUBY)\n  #{text}\nRUBY\n")) }
    refused.call("@seen", "@count", "puts a.instance_variable_get(:@seen)")
    refused.call("work", "tidy", "puts a.work + 1")
  end

  def test_classes_whose_parent_only_an_extension_shows
    files = { "a.rb" => "class Plain\n  def connect = blocking\n  private def blocking = 1\nend\n",
              "b.rb" => "class Datagram\n  private def blocking = 2\nend\n" }
    assert_kind_of Hash, rename("blocking", "waiting", files)
    extension = "plain = rb_define_class(\"Plain\", rb_cObject);\nrb_define_class(\"Datagram\", plain);\n"
    assert_match(/Datagram defines it too/, rename("blocking", "waiting", files.merge("e.c" => extension)))
  end

  def test_a_name_that_an_ancestor_outside_the_project_has_comes_with_a_warning
    Dir.mktmpdir do |root|
      caution = lambda do |parent, name = "@program_name"|
        File.write(File.join(root, "a.rb"), "class Mine < #{parent}\n  def initialize = #{name} = 1\nend\n")
        analysis = Declscope::Analysis.new(Declscope::Project.new(root:))
        analysis.rename_caution(analysis.sites.find { |site| site.decl.name == name }, "@other")
      end
      assert_match(/\A::OptionParser \(.*optparse\.rb:\d+\) may also define or use @program_name or @other\z/, caution.call("::OptionParser"))
      assert_nil caution.call("::OptionParser", "@odd_name")
      assert_equal "Vendor::Base may also define or use @program_name or @other", caution.call("Vendor::Base")
      assert_nil caution.call("StandardError")
      # Bundler has a module of the name, which is not what the project means.
      assert_equal "Plugin may also define or use @odd_name or @other", caution.call("Plugin", "@odd_name")
      File.write(File.join(root, "a.rb"), "class Mine < StandardError\n  private def detail = 1\nend\n")
      analysis = Declscope::Analysis.new(Declscope::Project.new(root:))
      own = analysis.sites.find { |site| site.decl.name == "detail" }
      assert_equal "StandardError may also define or use detail or full_message", analysis.rename_caution(own, "full_message")
      assert_nil analysis.rename_caution(own, "odd_detail")
    end
  end

  def test_a_name_that_a_gem_uses_with_the_module_comes_with_a_warning
    Dir.mktmpdir do |root|
      File.write(File.join(root, "a.rb"), "module Prism\n  class Mine\n    private def compact_child_nodes = 1\n    private def own_affair = 2\n  end\nend\n")
      File.write(File.join(root, "Gemfile.lock"), "GEM\n  specs:\n    prism (#{Gem.loaded_specs.fetch("prism").version})\n")
      caution = lambda do |name|
        analysis = Declscope::Analysis.new(Declscope::Project.new(root:))
        analysis.rename_caution(analysis.sites.find { |site| site.decl.name == name }, "other")
      end
      assert_nil caution.call("compact_child_nodes")
      File.write(File.join(root, "mine.gemspec"), "")
      assert_equal "the gem prism may also define or use compact_child_nodes or other", caution.call("compact_child_nodes")
      assert_nil caution.call("own_affair")
      File.write(File.join(root, "Gemfile.lock"), "PATH\n  remote: .\n  specs:\n    prism (#{Gem.loaded_specs.fetch("prism").version})\n")
      assert_nil caution.call("compact_child_nodes")
    end
  end

  def test_a_mixin_of_code_outside_the_project_may_meet_other_methods
    base = "module Base\n  def loc = build\n  private def build = 1\nend\n"
    set = "module Charset\n  def build = super + 1\nend\n"
    hosts = "::Outer::Node.include Base\n::Outer::Set.include Charset\n"
    assert_match(/b.rb:2 may also refer to it/, rename("build", "tidy", "a.rb" => base, "b.rb" => set + hosts))

    command = "class Command\n  def self.inherited(child) = child.prepend(Runner)\n  def go = check\n  private def check = 1\nend\n"
    runner = "module Runner\n  def run\n    check\n    super\n  end\nend\n"
    assert_match(/b.rb:3 may also refer to it/, rename("check", "tidy", "a.rb" => command, "b.rb" => runner))
    assert_empty changes(command + runner)
    job = "class Job\n  def run = check\nend\n"
    refute_empty changes(command + job)
    refute_match(/cannot|declaration/, rename("check", "tidy", "a.rb" => command, "b.rb" => job).to_s)
  end

  def test_calls_on_other_objects_reach_no_private_method
    source = "class A\n  def run(arg) = work(arg)\n  private def work(x) = x\nend\n"
    other = "job.work\njob&.work(1)\njob.work += 1\njob.work, rest = 1, 2\n"
    result = rename("work", "tidy", "a.rb" => source, "b.rb" => other)
    assert_equal({ "a.rb" => source.gsub("work", "tidy"), "b.rb" => other }, result)
  end

  def test_a_requested_rename_is_refused_when_it_could_miss_or_catch_something
    base = "class A\n  def run(arg) = work(arg)\n  private def work(x) = x\nend\n"
    refused = lambda do |reason, code = "", new = "tidy", source: base, **files|
      others = files.transform_keys { |name| name.to_s.tr("_", ".") }
      assert_match reason, rename("work", new, { "a.rb" => source, "b.rb" => code, **others })
    end
    refused.call(/b.rb:1 may also refer to it/, "x = { via: :work }")
    refused.call(/b.rb:2 may also refer to it/, "job.work\nx = %i[rest work]")
    refused.call(/b.rb:1 may also refer to it/, "PATTERN = '(send $#work _)'")
    refused.call(/v.erb may also refer to it/, v_erb: "<%= work %>")
    refused.call(/v.c may also refer to it/, v_c: 'rb_funcall(self, rb_intern("work"), 0);')
    refused.call(/names it computes/, "class A; def z(n) = send(n); end")
    refused.call(/computes names such as tidy/, "class A; def z(n) = send(\"ti\#{n}\"); end")
    refused.call(/A already has run/, "", "run")
    refused.call(/already uses arg/, "", "arg")
    refused.call(/already uses tidy/, "class B < A; def z = tidy; end")
    refused.call(/B defines it too/, "class B < A; def work(x) = 1; end")
    refused.call(/b.rb:1 may also refer to it/, "Class.new(A) { def work(x) = 2 }")
    refused.call(/any code may use it/, "A.class_eval do\n  def work(x) = 2\nend")
    refused.call(/defined more than once/, "A.class_eval do\n  private def work(x) = 2\nend")
    refused.call(/b.rb:2 may also refer to it/, "A.class_eval do |a|\n  def work(x) = 2\nend")
    refused.call(/b.rb:2 may also refer to it/, "a = A.new\ndef a.work(x) = 2")
    refused.call(/b.rb:3 may also refer to it/, "a = A.new\nclass << a\n  def work(x) = 2\nend")
    refused.call(/defined more than once/, "class A; private def work(x) = 2; end")
    refused.call(/b.rb:2 may also refer to it/, "class B < A\n  handle('x') { |request| work(request) }\nend")
    refused.call(/Ruby defines puts/, "", "puts")
    assert_match(/Ruby defines load for every object/, rename("load", "tidy", { "a.rb" => base.gsub("work", "load") }))
    refused.call(/any code may use it/, source: base.sub("private ", ""))
    %w[end self Tidy tidy= @tidy a\ b].each { |name| refused.call(/not a name/, "", name) }
  end

  def test_a_requested_rename_of_a_constant_or_a_shared_variable_is_refused
    source = "class A\n  LOW = 1\n  private_constant :LOW\n  def run = LOW\nend\n"
    { "MAX = 9\n" => "the top level", "class C\n  MAX = 2\nend\n" => "C" }.each do |other, owner|
      assert_equal("#{owner} already has MAX", rename("LOW", "MAX", "a.rb" => source, "b.rb" => other), other)
    end
    nested = "class A\n  class Low; end\n  private_constant :Low\n  def run = Low\nend\n"
    assert_match(/it is a class or module/, rename("Low", "High", "a.rb" => nested))
    mixin = "module M\n  def go = @seen = 1\n  def self.go = @seen = 2\nend\n"
    user = "class A\n  include M\n  def run = @seen\nend\n"
    assert_match(/they may be the same variable/, rename("@seen", "@count", "a.rb" => mixin, "b.rb" => user))
    assert_kind_of Hash, rename("@seen", "@count", "a.rb" => mixin.sub(/  def self.*\n/, ""), "b.rb" => user)
  end

  def test_a_variable_that_a_macro_names_keeps_its_name
    [":work", "[:other, :work!]", ":other, [work: 1]"].each do |args|
      source = "class A\n  option #{args}\n  def initialize = @work = 1\nend\n"
      assert_match(/ties it to another name/, rename("@work", "@tidy", { "a.rb" => source }))
    end
    source = "class A\n  attr_writer :work\n  private attr_reader :rest\n  def initialize = @work = @rest = 1\nend\n"
    assert_match(/ties it to work= at a.rb:2/, rename("@work", "@tidy", { "a.rb" => source }))
    assert_match(/ties it to @rest at a.rb:4/, rename("rest", "tidy", { "a.rb" => source }))
    child = "class B < A\n  def initialize = @work = 1\nend\n"
    assert_match(/ties it to another name/, rename("@work", "@tidy", { "a.rb" => "class A\n  option :work\nend\n", "b.rb" => child }))
    source = "class B\n  def initialize = @work = 1\nend\nclass A\n  attr_reader :work\n  def initialize = @work = 2\nend\n"
    assert_kind_of Hash, rename("@work", "@tidy", { "a.rb" => source })
    source = "class A\n  option :other\n  def initialize = @work = run(:work)\nend\n"
    assert_includes rename("@work", "@tidy", { "a.rb" => source })["a.rb"], "@tidy = run"
  end

  def test_a_variable_that_computed_accessors_may_read_keeps_its_name
    [
      "class A\n  KEYS = %i[work]\n  attr_reader(*KEYS)\n  def initialize = @work = 1\nend\n",
      "class A\n  KEYS.each { |key| attr_reader key }\n  def initialize = @work = 1\nend\n",
      "class A\n  def initialize = @work = 1\n  def dump = instance_variables.first\nend\n"
    ].each { |source| assert_match(/names it computes/, rename("@work", "@tidy", { "a.rb" => source })) }
  end
end
