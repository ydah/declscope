# frozen_string_literal: true

require "minitest/autorun"
require "minitest/mock"
require "tmpdir"
require "json"
require "open3"
require "fileutils"
require "declscope"

class EvidenceTest < Minitest::Test
  parallelize_me!

  EXE = File.expand_path("../exe/declscope", __dir__)
  LIB = File.expand_path("../lib", __dir__)

  def cli(status, *args)
    out, err, result = Open3.capture3({ "DECLSCOPE_SERVER" => "0" }, RbConfig.ruby, EXE, *args, chdir: @root)
    assert_equal status, result.exitstatus, "#{out}\n#{err}"
    [1, 2].include?(status) ? err : out
  end

  def findings = JSON.parse(cli(3, "--format", "json"))["findings"].map { |d| [d["declaration"], d["evidence"]] }.sort

  def write(path, text) = File.write(File.join(@root, path), text)

  def test_evidence_that_is_not_an_object_is_an_error
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      FileUtils.mkdir_p(File.join(@root, "tmp/declscope"))
      write("Gemfile", "")
      write("tmp/declscope/trace.json", "[]")
      _, err, result = Open3.capture3({ "DECLSCOPE_SERVER" => "0" }, RbConfig.ruby, EXE, chdir: @root)
      assert_equal 1, result.exitstatus
      assert_match(/trace\.json: not a record/, err)
    end
  end

  def test_snapshot_doctor_and_trace
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      write("Gemfile", "")
      write(".declscope.yaml", "snapshot: {require: [app.rb]}")
      write("app.rb", "%w[helpers base child worker].each { |f| require_relative f }\nObject.const_get(:Base).include(Helpers)\n")
      write("helpers.rb", "module Helpers\n  private def help = 1\nend\n")
      write("base.rb", <<~RUBY)
        class Base
          %w[a b].each do |name|
            define_method("gen_\#{name}") { name }
            private "gen_\#{name}"
          end
        end
      RUBY
      write("child.rb", "class Child < Base\n  def run = [gen_a, help]\nend\n")
      write("worker.rb", "class Worker\n  private def secret = 1\nend\n")
      write("caller.rb", "class Caller\n  def ready = 1\n\n  def call(name)\n    Worker.new.send(name)\n  end\nend\n")
      assert_empty cli(0)

      assert_match(/Recorded \d+ modules?/, cli(0, "snapshot"))
      assert_equal [["method Base#gen_a", ["static"]], ["method Helpers#help", ["static"]]], findings
      doctor = JSON.parse(cli(0, "doctor", "--format", "json"))
      assert_equal %w[Base Child], doctor["chains"].map { |row| row["module"] }
      assert_includes doctor["methods"].map { |m| [m["method"], m["issue"]] }, ["Base#gen_a", "runtime only"]

      script = <<~RUBY
        require "declscope/trace"
        Declscope::Trace.start(output: "tmp/declscope/trace")
        require_relative "app"
        require_relative "caller"
        Caller.new.call(:secret)
      RUBY
      _, err, status = Open3.capture3(RbConfig.ruby, "-I", LIB, "-e", script, chdir: @root)
      assert status.success?, err
      assert_match(/Recorded 1 call in/, cli(0, "trace", "merge"))
      assert_includes findings, ["method Worker#secret", ["observed"]]
      assert_match(/^caller.rb:5:5: method secret\n  owner: Caller \(instance\)\n(?:  .*\n)*  evidence: observed$/, cli(0, "explain", "caller.rb:5"))

      write("base.rb", File.read(File.join(@root, "base.rb")) + "# changed\n")
      assert_equal [["method Worker#secret", ["observed"]]], findings
    end
  end

  def test_the_doctor_tells_where_syntax_and_runtime_differ
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      write("Gemfile", "")
      write(".declscope.yaml", "packs: {enable: [activesupport]}")
      write("mixin.rb", "module Mixin; end\n")
      write("odd.rb", "class Odd\n  def shown = 1\n  delegate :hidden, :open, to: :shown, private: true\n  def self.made = 1\nend\n")
      write("even.rb", "class Even; end\n")
      write("status.rb", "class Process::Status; end\nclass File::Stat; end\n")
      write("shop.rb", "class Shop; include Inner; end\nclass String; end\n")
      assert_equal "declscope: no snapshot: run declscope snapshot first\n", cli(2, "doctor")
      write("outer.rb", <<~CODE)
        module Outer
          extend ActiveSupport::Concern
          include Plain
          include Inner
        end
        module Plain; end
        module Inner
          extend ActiveSupport::Concern
          include Part
          included { include Late }
        end
        module Part; end
        module Late; end
        module Partial
          extend ActiveSupport::Concern
          include Part
        end
      CODE
      require "digest"
      FileUtils.mkdir_p(File.join(@root, "tmp/declscope"))
      chain = ->(*ancestors, **methods) { { "ancestors" => [*ancestors, "Object"], "singleton" => [], "methods" => methods.transform_keys(&:to_s) } }
      write("tmp/declscope/snapshot.json", JSON.generate(
        "version" => 1, "others" => {},
        "files" => %w[mixin.rb odd.rb even.rb outer.rb status.rb shop.rb].to_h { |f| [f, Digest::SHA256.file(File.join(@root, f)).hexdigest] },
        "modules" => { "Mixin" => chain.call("Mixin"), "Even" => chain.call("Even"),
                       "Odd" => chain.call("Odd", "Mixin", "instance shown": ["private", "odd.rb", 2], "instance hidden": ["private", nil, nil],
                                                           "instance open": ["public", nil, nil], "singleton made": ["public", "odd.rb", 4],
                                                           "singleton extra": ["public", "odd.rb", 5],
                                                           "instance a b": ["public", "odd.rb", 6], "instance copied": ["public", "odd.rb", 2],
                                                           "instance method_missing": ["private", "odd.rb", 5]),
                       "Shop" => chain.call("Shop"), "String" => chain.call("String", "Comparable"),
                       "Process::Status" => chain.call("Process::Status"), "File::Stat" => chain.call("File::Stat", "Comparable"),
                       "Outer" => chain.call("Outer", "Plain").merge("singleton" => [%w[ActiveSupport::Concern instance]]),
                       "Inner" => chain.call("Inner", "Part").merge("singleton" => [%w[ActiveSupport::Concern instance]]),
                       "Partial" => chain.call("Partial").merge("singleton" => [%w[ActiveSupport::Concern instance]]),
                       **%w[Plain Part Late].to_h { |name| [name, chain.call(name)] } }
      ))
      assert_equal <<~TEXT, cli(0, "doctor", "--packs")
        ancestor chains: 9 of 12 fresh project modules agree (75.0%), 0 stale
          Odd
            syntax:  Odd
            runtime: Odd, Mixin
          Partial
            syntax:  Partial, Part
            runtime: Partial
          Shop
            syntax:  Shop, Late, Inner, Part
            runtime: Shop
        methods: 3 disagreements
          Odd#a b: runtime only (odd.rb:6)
          Odd#shown: public in syntax, private at runtime (odd.rb:2)
          Odd.extra: runtime only (odd.rb:5)
        not loaded: 0 modules
        pack claims: 1 disagreement
          Odd#open: delegate claims private, runtime has public
      TEXT
      write("even.rb", "class Even; end # changed\n")
      assert_includes cli(0, "doctor"), "11 fresh project modules agree (72.7%), 1 stale\n"
    end
  end

  # An index of the files with a record of another run, whose files were as given in changed if they changed since.
  def index(files, modules: {}, others: {}, calls: [], changed: {})
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      write("Gemfile", "")
      files.each { |path, text| write(path, text) }
      digests = files.merge(changed).to_h { |path, text| [path, Digest::SHA256.hexdigest(text)] }
      modules = modules.transform_values { |data| { "ancestors" => [], "singleton" => [], "methods" => {} }.merge(data) }
      evidence = Declscope::Evidence.new({ "files" => digests, "modules" => modules, "others" => others }, { "files" => digests, "calls" => calls })
      sources = Declscope::Project.new(root: @root).sources
      Declscope::Index.new(sources, evidence: evidence.bind(sources))
    end
  end

  def test_methods_that_only_the_run_had
    text = "class Odd\n  build :one\nend\n"
    methods = { "instance one" => ["private", "odd.rb", 2], "instance a b" => ["public", "odd.rb", 2], "instance initialize" => ["private", "odd.rb", 2],
                "instance strange" => ["public", nil, nil], "instance far" => ["public", "lost.rb", 1] }
    files = { "odd.rb" => text, "build.rb" => "class Build; end\n" }
    record = { modules: { "Odd" => { "ancestors" => %w[Odd Object], "methods" => methods } } }
    found = index(files, **record)
    assert_empty found.module_files.keys - %w[Odd Build]
    assert_equal ["a b", "one"], found.declarations_in("odd.rb").select { |d| d.kind == :method }.map(&:name).sort
    one = found.declarations_in("odd.rb").find { |d| d.name == "one" }
    assert_equal ["build :one", 2, 2], [one.location.slice(text), one.location.start_line, one.location.start_column]
    # A method comes from a file that changed since, or the class is gone.
    record[:modules]["Odd"]["methods"]["instance two"] = ["private", "build.rb", 1]
    assert_equal ["Odd"], index(files, **record, changed: { "build.rb" => "" }).declarations_in("odd.rb").map(&:name)
    gone = index({ "a.rb" => "class A; end\n" }, modules: { "Gone" => { "ancestors" => %w[Gone Object] } })
    assert_equal ["A"], gone.modules
    # Without the module, what the record has above a class is no longer so.
    mixed = { "M" => { "ancestors" => ["M"] }, "C" => { "ancestors" => %w[C M Late Object] } }
    late = lambda do |module_file|
      files = { "c.rb" => "class C; include M; end\n", "late.rb" => "module Late; end\n", "m.rb" => module_file }
      index(files, modules: mixed, changed: { "m.rb" => module_file }).chain("C", :instance).map(&:first)
    end
    assert_equal [%w[C M Late Object], %w[C]], [late.call("module M; end\n"), late.call("module N; end\n")]
  end

  def test_names_that_a_library_defines
    record = { modules: { "Odd" => { "methods" => {}, "ancestors" => %w[Odd Low], "singleton" => [%w[Odd singleton], %w[High instance]] },
                          "Low" => { "methods" => { "instance a b" => ["public", nil, nil], "singleton low" => ["public", nil, nil] } } },
               others: { "High" => %w[high] } }
    evidence = Declscope::Evidence.new(record.transform_keys(&:to_s), nil)
    assert_equal ["a b", "high", "low"], evidence.defined_names("Odd").sort
  end

  def test_calls_from_files_that_changed_or_went
    files = { "a.rb" => "class A\n  private def work = 1\nend\n", "b.rb" => "A.new.go\n\nclass B\n  def run = 1\nend\n", "c.rb" => "1\n" }
    calls = %w[b.rb c.rb d.rb].map { |path| [path, 1, "A", "work", "instance"] }
    found = index(files, calls:, changed: { "c.rb" => "2\n" })
    uses = found.uses(found.declarations_in("a.rb").find { |d| d.name == "work" })
    # The call is above the class, not in the method that comes later.
    assert_equal [["b.rb", "Object"]], uses.map { |use| [use.file.path, use.owner] }
  end

  def test_fixes_are_checked_with_the_evidence
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      { "Gemfile" => "", "a.rb" => "class A\n  private def work = 1\nend\n", "b.rb" => "class B < A; def go = work; end\n" }.each { |path, text| write(path, text) }
      project = Declscope::Project.new(root: @root)
      analysis = Declscope::Analysis.new(project, evidence: Declscope::Evidence.new(nil, { "files" => {}, "calls" => [] }).bind(project.sources))
      analysis.verify
      assert_equal ["  # declscope:shared(descendants)\n"], analysis.diagnostics.flat_map(&:edits).map(&:text)
    end
  end

  # Either directive may go, but not both, as only the trace knows.
  def test_a_fix_that_the_evidence_refuses
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      { "Gemfile" => "", "a.rb" => "# declscope:shared\nclass A\n  # declscope:shared\n  private def work = 1\nend\n",
        "b.rb" => "class B < A\n  def go(name) = send(name)\nend\n" }.each { |path, text| write(path, text) }
      project = Declscope::Project.new(root: @root)
      edits = [[], [["b.rb", 2, "A", "work", "instance"]]].map do |calls|
        files = %w[a.rb b.rb].to_h { |path| [path, Digest::SHA256.file(File.join(@root, path)).hexdigest] }
        analysis = Declscope::Analysis.new(project, evidence: Declscope::Evidence.new(nil, { "files" => files, "calls" => calls }).bind(project.sources))
        analysis.verify
        analysis.diagnostics.flat_map(&:edits).size
      end
      assert_equal [2, 0], edits
    end
  end

  def test_where_a_trace_puts_the_calls_that_it_saw
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      write("Gemfile", "")
      write("base.rb", "class Base\n  private\n\n  def work = 1\n  def rest = 2\nend\n")
      write("child.rb", <<~CODE)
        class Child < Base
          def go(name) = work + send(name)

          def far(name)
            2.times do
              send(name)
            end
          end
          def one(name) = send(name)
        end
        \tChild.new.send(:initialize)
      CODE
      require "digest"
      FileUtils.mkdir_p(File.join(@root, "tmp/declscope"))
      calls = [[2, "work"], [6, "rest"], [9, "rest"], [11, "rest"], [2, "gone"]].map { |line, name| ["child.rb", line, "Base", name, "instance"] }
      record = lambda do |calls|
        files = %w[base.rb child.rb page.rb].select { |f| File.exist?(File.join(@root, f)) }
        write("tmp/declscope/trace.json", JSON.generate(
          "version" => 1, "files" => files.to_h { |f| [f, Digest::SHA256.file(File.join(@root, f)).hexdigest] },
          "calls" => [*calls, ["base.rb", 4, "Base", "rest", "instance"], ["lost.rb", 1, "Base", "rest", "instance"]]
        ))
      end
      record.call(calls)
      uses = ->(name) { JSON.parse(cli(0, "explain", name, "--format", "json"))["uses"].map { |use| use.values_at("location", "evidence") } }
      assert_equal [["child.rb:2:18", %w[static observed]]], uses.call("Base#work")
      assert_equal [["child.rb:6:7", ["observed"]], ["child.rb:9:3", ["observed"]], ["child.rb:11:2", ["observed"]]], uses.call("Base#rest")
      assert_match(/tests used it where syntax shows no use/, cli(2, "rename", "Base#rest", "last", "--force"))
      # The library does not load a Rakefile, but it was seen to call its method.
      write("Rakefile", "def lone = 1\n")
      write("page.rb", "class Page\n  def go = lone\nend\n")
      assert_empty uses.call("Object#lone")
      record.call([["page.rb", 2, "Object", "lone", "instance"]])
      assert_equal [["page.rb:2:12", %w[static observed]]], uses.call("Object#lone")
      record.call(calls)
      owners = %w[6:7 9:3 11:2].map { |place| cli(0, "explain", "child.rb:#{place}")[/owner: (.*)/, 1] }
      assert_equal ["Child (instance)", "Child (instance)", "Object (instance)"], owners
    end
  end

  # Editing child.rb outdates the record that hides the crossing into base.rb. That is no fault of the edit.
  def test_fixes_survive_the_records_they_outdate
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      write("Gemfile", "")
      write("base.rb", "class Base\n  private def work = 1\nend\n")
      write("child.rb", "class Child < Base\n  def run = work\n  private def own = 1\nend\n")
      write("grand.rb", "class Grand < Child; def go = own; end\n")
      write("lone.rb", "class Lone\n  private def far = 1\nend\n")
      write("near.rb", "class Near < Lone; def go = far; end\n")
      require "digest"
      FileUtils.mkdir_p(File.join(@root, "tmp/declscope"))
      write("tmp/declscope/snapshot.json", JSON.generate(
        "version" => 1, "others" => {},
        "files" => %w[base.rb child.rb grand.rb].to_h { |f| [f, Digest::SHA256.file(File.join(@root, f)).hexdigest] },
        "modules" => { "Base" => %w[Base Object], "Child" => %w[Child Object], "Grand" => %w[Grand Child Object] }
          .transform_values { |chain| { "ancestors" => chain, "singleton" => [], "methods" => {} } }
      ))
      found = JSON.parse(cli(3, "--format", "json"))["findings"].map { |d| [d["declaration"], d["fix"]] }
      assert_equal [["method Child#own", true], ["method Lone#far", true]], found
      # An edit elsewhere leaves the record as it is, and what it hides stays hidden.
      write("grand.rb", "class Grand < Child; end\n")
      found = JSON.parse(cli(3, "--format", "json"))["findings"].map { |d| [d["declaration"], d["fix"]] }
      assert_equal [["method Lone#far", true]], found
    end
  end

  def test_dead_leaves_out_overrides_of_a_library_only_the_snapshot_shows
    Dir.mktmpdir do |dir|
      @root = File.join(File.realpath(dir), "app")
      FileUtils.mkdir_p(@root)
      write("../odd_vendor.rb", "module OddVendor; class Server; def run = odd_hook; def odd_hook = 1; end; end")
      write("Gemfile", "")
      write(".declscope.yaml", "snapshot: {require: [app.rb]}")
      write("app.rb", "require_relative '../odd_vendor'\nclass App < OddVendor::Server\n  private def odd_hook = 2\nend\n")
      cli(0, "snapshot")
      assert_empty JSON.parse(cli(0, "dead", "--format", "json"))["findings"]
    end
  end

  def test_snapshot_of_applications_that_print_or_fail
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      write("Gemfile", "")
      write(".declscope.yaml", "snapshot: {require: [app.rb], timeout: 60}")
      write("app.rb", <<~RUBY)
        puts "Booting"
        system("echo child")
        at_exit { puts "Bye" }
        class Odd
          def self.ancestors = raise("not these")
          private def work = 1
        end
      RUBY
      assert_equal "Recorded 1 module", cli(0, "snapshot")[/\ARecorded \d+ modules?/]

      { "raise 'no database'" => "no database", "exit" => "app.rb:1", "warn 'gone'; exit!" => "gone" }.each do |code, reason|
        write("app.rb", "#{code}\n")
        assert_match(/\Adeclscope: snapshot failed: .*#{reason}/m, cli(1, "snapshot"))
      end
      write("app.rb", "def odd(n) = n.zero? ? raise('deep') : odd(n - 1)\nodd(9)\n")
      assert_equal ["deep (RuntimeError)", *["from app.rb:1"] * 4], cli(1, "snapshot").lines.map { |line| line[/deep.*|from .*?:1/].sub(/ \S*app/, " app") }
    end
  end

  def test_what_a_snapshot_records
    Dir.mktmpdir do |dir|
      @root = File.join(File.realpath(dir), "app")
      FileUtils.mkdir_p(File.join(@root, "lib"))
      write("../odd_vendor.rb", "module OddBelow; def deep = 1; end\nmodule OddVendor; include OddBelow; def far = 1; private def near = 1; end\nmodule OddLoose; def self.below(base) = const_set(:Child, Class.new(base)); end\nmodule OddFront; def odd = super; def even = super; end\nclass OddOutside; def out = 1; end\n")
      write("Gemfile", "")
      write(".declscope.yaml", "snapshot: {require: [odd_shop], eager_load: true}")
      write("lib/odd_shop.rb", <<~CODE)
        require_relative "../../odd_vendor"
        class OddShop
          include OddVendor
          extend OddVendor
          def open = 1
          protected def half = 1
          private def shut = 1
          def self.make = new
          private_class_method def self.hide = 1
          define_method(:built) { 1 }
          BUILT = Class.new { def lost = 1 }.new
          Class.new(self) { def lost = 1 }
          OddLoose.below(self)
          prepend OddFront
          private def odd = 1
          protected def even = 1
        end
        class OddOutside; def in = 1; end
        module Rails
          def self.application = self
          def self.eager_load! = require("odd_late")
        end
      CODE
      write("lib/odd_late.rb", "class OddLate < Class.new(OddShop); end\n")
      assert_match(/\ARecorded \d+ modules/, cli(0, "snapshot"))
      record = JSON.parse(File.read(File.join(@root, "tmp/declscope/snapshot.json")))
      assert_equal %w[OddLate OddOutside OddShop Rails], record["modules"].keys.sort
      assert_equal %w[lib/odd_late.rb lib/odd_shop.rb], record["files"].keys.grep(/lib/)
      shop, late = record["modules"].values_at("OddShop", "OddLate")
      at = ->(visibility, line) { [visibility, "lib/odd_shop.rb", line] }
      assert_equal({ "instance open" => at.call("public", 5), "instance half" => at.call("protected", 6), "instance shut" => at.call("private", 7),
                     "instance built" => at.call("public", 10), "singleton make" => at.call("public", 8), "singleton hide" => at.call("private", 9) }, shop["methods"].except("instance odd", "instance even"))
      # Whatever a prepended module has of the same name.
      assert_equal %w[private protected], shop["methods"].values_at("instance odd", "instance even").map(&:first)
      assert_equal({}, late["methods"])
      assert_equal %w[OddLate OddFront OddShop OddVendor OddBelow Object], late["ancestors"].first(6)
      assert_equal [%w[OddLate singleton], %w[OddShop singleton], %w[OddVendor instance], %w[OddBelow instance], %w[Object singleton], %w[BasicObject singleton], %w[Class instance]], late["singleton"].first(7)
      assert_equal ["public", nil, nil], record["modules"]["OddOutside"]["methods"]["instance out"]
      assert_equal %w[far near], record["others"]["OddVendor"]
      assert_includes record["others"]["Kernel"], "puts"
      refute(record["others"].key?("OddShop") || record["others"].key?("OddLoose"))
    end
  end

  def test_a_snapshot_that_ends_as_its_time_is_up
    require "declscope/snapshot"
    Dir.mktmpdir do |root|
      File.write(File.join(root, "a.rb"), "class A; end\n")
      input = { root: File.realpath(root), require: ["a.rb"], eager_load: false, modules: ["A"] }
      data = Process.stub(:kill, ->(*) { raise Errno::ESRCH }) { Declscope::Snapshot.capture({}, input, 0, root) }
      assert_equal ["A"], data.fetch("modules").keys
      File.write(File.join(root, "a.rb"), "sleep 60\n")
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      error = assert_raises(Declscope::Error) { Declscope::Snapshot.capture({}, input, 1, root) }
      assert_equal "snapshot timed out after 1 seconds", error.message
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 40
      File.write(File.join(root, "a.rb"), "7.times { |i| warn i }\nexit!(3)\n")
      assert_equal "3\n2\n3\n4\n5\n6\n", Declscope::Snapshot.capture({}, input, 60, root).sub(/\Apid \d+ exit /, "")
    end
  end

  def test_snapshot_finds_what_loads_a_gem
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      FileUtils.mkdir_p(File.join(@root, "lib/odd/shop"))
      write("Gemfile", "")
      write("lib/odd/shop.rb", "require 'odd/shop/cart'\n")
      write("lib/odd/shop/cart.rb", "class OddCart\n  private def total = 1\nend\n")
      assert_match(/neither config.environment.rb nor .*snapshot\.require/, cli(2, "snapshot"))

      write("odd-shop.gemspec", "")
      assert_match(/\ARecorded 1 module /, cli(0, "snapshot"))
      File.delete(File.join(@root, "odd-shop.gemspec"))
      %w[odd/shop lib/odd/shop lib/odd/shop.rb].each do |name|
        write(".declscope.yaml", "snapshot: {require: [#{name}]}")
        assert_match(/\ARecorded 1 module /, cli(0, "snapshot"))
      end

      FileUtils.mkdir_p(File.join(@root, "test"))
      write("lib/odd/lazy.rb", "class OddLazy; end\nclass OddCart; end\n")
      write("test/odd_helper.rb", "class OddHelper; end\n")
      assert_match(/^1 module did not load; /, cli(0, "snapshot"))
      assert_equal [{ "module" => "OddLazy", "file" => "lib/odd/lazy.rb" }], JSON.parse(cli(0, "doctor", "--format", "json"))["unloaded"]
      assert_match(%r{^not loaded: 1 module\n  lib/odd: 1$}, cli(0, "doctor"))

      write(".declscope.yaml", "snapshot: {require: [lib/none.rb]}")
      failure = cli(1, "snapshot")
      assert_match(%r{\Adeclscope: snapshot failed: cannot load such file -- lib/none\.rb \(LoadError\)$}, failure)
      refute_match(/probe\.rb/, failure)
    end
  end

  def test_a_trace_covers_tests_that_run_at_exit
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      write("Gemfile", "")
      write("worker.rb", "class Worker\n  private def secret = 1\nend\n")
      write("caller.rb", "class Caller\n  def call(name) = Worker.new.send(name)\nend\n")
      script = <<~RUBY
        at_exit { Caller.new.call(:secret) }
        require "declscope/trace"
        2.times { Declscope::Trace.start }
        class Odd
          def self.instance_method(name) = raise("not this")
          private def work = 1
        end
        require "./worker"
        require "./caller"
        File.write("made.rb", "Worker.new.send(:secret)")
        load "./made.rb"
        File.delete("made.rb")
      RUBY
      _, err, status = Open3.capture3(RbConfig.ruby, "-I", LIB, "-e", script, chdir: @root)
      assert status.success? && err.empty?, err
      cli(0, "trace", "merge")
      assert_equal [["caller.rb", 2, "Worker", "secret", "instance"]], JSON.parse(File.read(File.join(@root, "tmp/declscope/trace.json")))["calls"]
    end
  end

  def test_what_a_trace_records
    Dir.mktmpdir do |dir|
      @root = File.join(File.realpath(dir), "app")
      Dir.mkdir(@root)
      write("Gemfile", "")
      write("../far.rb", "class Worker\n  private def far = 1\nend\ndef outside(worker) = worker.send(:secret)\n")
      write("worker.rb", <<~CODE)
        class Worker
          private def secret = 1
          protected def half = 1
          def open = secret
          private_class_method def self.make = 1
          class << self
            private def build = 1
          end
          def self.attached_object = nil
        end
        Odd = Worker.new
        def Odd.alone = 1
        Odd.singleton_class.send(:private, :alone)
        Unnamed = [Class.new { private def lost = 1 }.new]
        class Behind
          private def hid = 1
        end
      CODE
      write("caller.rb", <<~CODE)
        worker = Worker.new
        worker.open
        2.times { worker.send(:secret) }
        worker.send(:half)
        worker.send(:far)
        Worker.send(:make)
        Worker.send(:build)
        Odd.send(:alone)
        Unnamed.first.send(:lost)
        outside(worker)
        module Front; def hid = super; end
        Behind.prepend(Front)
        Behind.new.hid
        Early.new.send(:soon)
        eval("Early.new.send(:soon)", binding, File.join(__dir__, "view.erb"), 5)
      CODE
      write("early.rb", "class Early\n  private def soon = 1\nend\n")
      script = 'require "declscope/trace"; require "./early"; start = -> { Declscope::Trace.start(output: "log/trace") }; start.call; ' \
               'require "../far"; require "./worker"; load "./caller.rb"; start.call; Declscope::Trace.stop; Declscope::Trace.stop; load "./later.rb"; ' \
               'Declscope::Trace.start(output: "log/again"); load "./later.rb"; Declscope::Trace.stop; puts Process.pid'
      write("view.erb", "")
      write("later.rb", "Worker.new.send(:secret)\n")
      out, err, status = Open3.capture3(RbConfig.ruby, "-I", LIB, "-e", script, chdir: @root)
      assert status.success? && err.empty?, err
      assert_equal ["trace-#{out.strip}.json"], Dir.children(File.join(@root, "log/trace"))
      record = JSON.parse(File.read(File.join(@root, "log/trace/trace-#{out.strip}.json")))
      assert_equal({ "version" => 1, "files" => %w[caller.rb view.erb].to_h { |path| [path, Digest::SHA256.file(File.join(@root, path)).hexdigest] },
                     "calls" => [["caller.rb", 3, "Worker", "secret", "instance"], ["caller.rb", 6, "Worker", "make", "singleton"], ["caller.rb", 7, "Worker", "build", "singleton"],
                                 ["caller.rb", 11, "Behind", "hid", "instance"], ["caller.rb", 14, "Early", "soon", "instance"], ["view.erb", 5, "Early", "soon", "instance"]] }, record)
      again = JSON.parse(File.read(File.join(@root, "log/again/trace-#{out.strip}.json")))
      assert_equal [["later.rb", 1, "Worker", "secret", "instance"]], again["calls"]
    end
  end

  def test_a_trace_started_in_a_subdirectory_covers_the_project
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      FileUtils.mkdir_p(File.join(@root, "test"))
      write("Gemfile", "")
      write("worker.rb", "class Worker\n  private def secret = 1\nend\n")
      write("caller.rb", "class Caller\n  def call(name) = Worker.new.send(name)\nend\n")
      script = 'require "declscope/trace"; Declscope::Trace.start; require "../worker"; require "../caller"; Caller.new.call(:secret)'
      _, err, status = Open3.capture3(RbConfig.ruby, "-I", LIB, "-e", script, chdir: File.join(@root, "test"))
      assert status.success?, err
      assert_match(/\ARecorded 1 call /, cli(0, "trace", "merge"))
    end
  end

  def test_a_trace_tells_the_copies_of_a_module_function_apart
    [%w[a b], %w[b a]].each do |order|
      Dir.mktmpdir do |dir|
        @root = File.realpath(dir)
        write("Gemfile", "")
        write("util.rb", "module Util\n  module_function\n  def one = 1\nend\n")
        write("user.rb", "class User\n  include Util\n  def a = Util.one\n  def b = one\nend\n")
        script = 'require "declscope/trace"; Declscope::Trace.start; require "./util"; require "./user"; ARGV.each { |name| User.new.send(name) }'
        _, err, status = Open3.capture3(RbConfig.ruby, "-I", LIB, "-e", script, *order, chdir: @root)
        assert status.success?, err
        cli(0, "trace", "merge")
        calls = JSON.parse(File.read(File.join(@root, "tmp/declscope/trace.json")))["calls"]
        assert_equal [["user.rb", 4, "Util", "one", "instance"]], calls, order.inspect
      end
    end
  end

  def test_merging_records_of_several_runs
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      records = File.join(@root, "tmp/declscope/trace")
      write("Gemfile", "")
      assert_match(/\Adeclscope: no records of a trace in /, cli(1, "trace", "merge"))
      refute_path_exists File.join(@root, "tmp/declscope/trace.json")

      FileUtils.mkdir_p(records)
      { "10" => ["new", 2], "9" => ["old", 1] }.each do |pid, (digest, line)|
        path = File.join(records, "trace-#{pid}.json")
        File.write(path, JSON.generate(version: 1, files: { "b.rb" => digest }, calls: [["b.rb", line, "A", "secret", "instance"]]))
        File.utime(Time.at(line), Time.at(line), path)
      end
      cli(0, "trace", "merge")
      assert_equal [2], JSON.parse(File.read(File.join(@root, "tmp/declscope/trace.json")))["calls"].map { |call| call[1] }

      FileUtils.mkdir_p(File.join(@root, "other"))
      FileUtils.cp(File.join(records, "trace-9.json"), File.join(@root, "other"))
      cli(0, "trace", "merge", "other", "-o", "new/one.json")
      assert_equal [1], JSON.parse(File.read(File.join(@root, "new/one.json")))["calls"].map { |call| call[1] }
      assert_match(/\Adeclscope: usage: declscope trace merge \[DIR\]/, cli(2, "trace", "other"))

      File.write(File.join(records, "trace-11.json"), '{"files":')
      assert_match(/\Adeclscope: .*trace-11.json: /, cli(1, "trace", "merge"))

      ['{"version":1}', '{"version":2,"files":{},"calls":[]}', "[]"].each do |record|
        write("tmp/declscope/trace.json", record)
        assert_match(/\Adeclscope: .*trace.json: not a record/, cli(1))
      end
    end
  end

  def test_a_method_that_a_trace_saw_calling_is_not_dead
    Dir.mktmpdir do |dir|
      @root = File.join(File.realpath(dir), "app")
      FileUtils.mkdir_p(@root)
      write("Gemfile", "")
      write("helper.rb", "module Helper\n  private def odd_helper = 1\n  private def odd_spare = 1\nend\n")
      write("app.rb", "require_relative 'helper'\nclass App\n  include Helper\n  private def odd_entry = odd_helper\n  private def odd_other = odd_spare\nend\n")
      write("../run.rb", <<~'RUBY')
        require "declscope/trace"
        Declscope::Trace.start(output: "tmp/declscope/trace")
        require "./app"
        App.new.send(:odd_entry)
      RUBY
      dead = -> { JSON.parse(cli(3, "dead", "--format", "json"))["findings"].map { |d| d["declaration"].split("#").last }.sort }
      assert_equal %w[odd_entry odd_helper odd_other odd_spare], dead.call
      system(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "../run.rb", chdir: @root, exception: true)
      cli(0, "trace", "merge")
      assert_equal %w[odd_other odd_spare], dead.call
    end
  end

  def test_snapshot_allows_renames_below_gem_ancestors
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      write("Gemfile", "")
      write(".declscope.yaml", "rules: {naming: {qualify: always, fix: true}}")
      write("account.rb", "class User < ActiveRecord::Base\n  private def token = 1\n  def run = token\nend\n")
      edits = -> { JSON.parse(cli(3, "--format", "json"))["findings"].map { |d| d["fix"] } }
      assert_equal [false], edits.call
      require "digest"
      snapshot = lambda do |gem_methods|
        FileUtils.mkdir_p(File.join(@root, "tmp/declscope"))
        write("tmp/declscope/snapshot.json", JSON.generate(
          "version" => 1, "files" => { "account.rb" => Digest::SHA256.file(File.join(@root, "account.rb")).hexdigest },
          "modules" => { "User" => { "ancestors" => %w[User ActiveRecord::Base Object],
                                     "singleton" => [%w[User singleton]],
                                     "methods" => { "instance token" => ["private", "account.rb", 2] } } },
          "others" => { "ActiveRecord::Base" => gem_methods }
        ))
      end
      snapshot.call(["save"])
      assert_equal [true], edits.call
      snapshot.call(["account_token"])
      assert_equal [false], edits.call
    end
  end
end
