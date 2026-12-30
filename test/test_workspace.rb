# frozen_string_literal: true

require "minitest/autorun"
require "minitest/mock"
require "tmpdir"
require "fileutils"
require "declscope/workspace"
require "declscope/server"
require "json"
require "digest"
require "open3"

class WorkspaceTest < Minitest::Test
  CLASSES = %w[Base Child Other Mixin].freeze
  NAMES = %w[m0 m1 m2 m3 @v @w @@c].freeze

  def random_file(rng, name)
    return ["", "m1\n"].sample(random: rng) if rng.rand < 0.05

    klass = name.delete_prefix("spec/").delete_suffix("_spec").capitalize
    lines = []
    lines << "# declscope:namespace base" << "" if rng.rand < 0.05
    lines << "# declscope:shared(#{%w[descendants child ancestors].sample(random: rng)})" if rng.rand < 0.2
    lines << case rng.rand(4)
             when 0 then "class #{klass} < #{[*CLASSES, "Vendor::Base"].sample(random: rng)}"
             when 1 then "module #{klass}"
             when 2 then "class #{CLASSES.sample(random: rng)}"
             else "class #{klass}"
             end
    lines << "  #{%w[include extend prepend].sample(random: rng)} #{CLASSES.sample(random: rng)}" if rng.rand < 0.4
    lines << "  included do\n    include Other\n    before_save :m1\n    before_save { m2 }\n  end" if rng.rand < 0.1
    lines << "  #{%w[include extend].sample(random: rng)} #{%w[Inner Base::Inner].sample(random: rng)}" if rng.rand < 0.2
    if rng.rand < 0.15
      hook, how = %w[included extended prepended].sample(random: rng), %w[include extend prepend].sample(random: rng)
      lines << "  def self.#{hook}(base) = base.#{how}(#{CLASSES.sample(random: rng)})"
    end
    lines << "  LIMIT = 1" if rng.rand < 0.3
    if rng.rand < 0.3
      lines << "  # declscope:#{%w[shared private shared(child)].sample(random: rng)}" if rng.rand < 0.3
      lines << "  private_constant :LIMIT"
    end
    lines << "  #{["class", "module"].sample(random: rng)} Inner; private def m2 = LIMIT; end" if rng.rand < 0.2
    lines << "  class Part < Inner; def go = m2; end" if rng.rand < 0.1
    lines << "  class #{%w[Inner Base Other::Inner].sample(random: rng)}::Deep < Inner; private def m1 = m2; end" if rng.rand < 0.2
    lines << "  # declscope:shared" << "  private_constant :Inner" if rng.rand < 0.1
    rng.rand(0..3).times do
      lines << "  # declscope:#{%w[shared private ignore].sample(random: rng)}" if rng.rand < 0.2
      lines << "  private def m#{rng.rand(4)} = #{NAMES.sample(random: rng)}"
    end
    lines << "  def initialize = @w = 1" if rng.rand < 0.2
    lines << "  private :m#{rng.rand(4)}" if rng.rand < 0.2
    lines << "  #{%w[alias alias_method].sample(random: rng)} :m#{rng.rand(4)}, :m#{rng.rand(4)}".sub(/alias (\S+),/, 'alias \1') if rng.rand < 0.2
    lines << "  def run = @v = #{%W[m#{rng.rand(4)} LIMIT #{CLASSES.sample(random: rng)}::LIMIT Inner::LIMIT super].sample(random: rng)}" if rng.rand < 0.6
    lines << "  def call(x) = #{%w[send(x) x.m1 eval(x) send(:m2) public_send(x)].sample(random: rng)}" if rng.rand < 0.15
    if rng.rand < 0.3
      lines << "  #{["before_save", "after_save :m1, if: ->", "test(:x)", "define_method(:m3)", "def self.make = before_save", "[2].each"].sample(random: rng)} { [1].each { m#{rng.rand(4)} } }"
    end
    lines << "end"
    lines << "module Kernel; private def m#{rng.rand(4)} = 1; end" if rng.rand < 0.05
    lines << "Vendor::Base.include #{CLASSES.sample(random: rng)}" if rng.rand < 0.15
    lines.join("\n") + "\n"
  end

  def outcome(analysis)
    analysis.verify
    [analysis.diagnostics.map { |d| [d.as_json, d.edits.map { |e| [e.start, e.finish, e.text] }] },
     analysis.findings.map { |d| [d.signature, d.state] },
     analysis.sites.map { |s| [s.label, s.decl.visibility, s.uses.map { |u| [u.file.path, u.location.to_a, u.via] }] },
     analysis.sites.map { |s| [s.label, *renames(analysis.index, s.decl)] }]
  end

  # Of several reasons, which comes first depends on the order in which the files were read.
  def renames(index, decl)
    name = "new_#{decl.name}"
    assert_nil index.rename_doubt(decl), "#{decl.owner} #{name}" if index.renamable?(decl, name)
    [index.renamable?(decl, name), index.rename_doubt(decl).nil?, index.rename_obstacle(decl, name).nil?, index.calls_on_objects(decl.name)]
  end

  # DECLSCOPE_SEEDS=1..200 runs more sequences than the default.
  def seeds
    first, last = ENV.fetch("DECLSCOPE_SEEDS", "1..4").split("..").map { |n| Integer(n) }
    first..last
  end

  def test_incremental_results_equal_a_full_analysis
    seen = replaced = strays = 0
    seeds.each do |seed|
      rng, typing = Random.new(seed), Random.new(seed)
      Dir.mktmpdir do |dir|
        root = File.realpath(dir)
        Dir.mkdir(File.join(root, "spec"))
        names = %w[base child other mixin extra spec/base_spec]
        names.each { |name| File.write(File.join(root, "#{name}.rb"), random_file(rng, name)) }
        workspace = Declscope::Workspace.new(root:)
        overlay = {}
        30.times do |step|
          rng.rand(1..2).times do
            name = names.sample(random: rng)
            path = File.join(root, "#{name}.rb")
            case rng.rand(7)
            when 0 then File.delete(path) if File.exist?(path)
            when 1
              overlay["#{name}.rb"] = random_file(rng, name)
              workspace.open("#{name}.rb", overlay["#{name}.rb"])
            when 2
              overlay.delete("#{name}.rb")
              workspace.close("#{name}.rb")
            when 3 then File.write(File.join(root, "view.erb"), "<%= #{NAMES.sample(random: rng)} %>")
            when 4
              File.write(File.join(root, ".declscope.yaml"),
                         ["{}", "rules: {surplus: loose}", "filter: {omit: [other.rb]}", "defaults: {instance_variables: shared}",
                          "rules: {naming: {qualify: ondemand}}"].sample(random: rng))
            else
              File.write(path, random_file(rng, name))
              File.utime(Time.now - 100 - step, Time.now - 100 - step, path) if rng.rand < 0.5
            end
          end
          full = Declscope::Analysis.new(Declscope::Project.new(root:, overlay:), fixes: :directives)
          incremental = workspace.analysis
          seen += incremental.diagnostics.size
          assert_equal outcome(full), outcome(incremental), "seed #{seed}, step #{step}"
          doubts = [full, incremental].map do |analysis|
            index = analysis.index
            [index.strays, NAMES.select { |name| index.adrift?(name) }, index.declarations.map { |decl| [decl.owner, decl.name, index.uncertain?(decl)] }.sort_by(&:to_s)]
          end
          assert_equal(*doubts, "seed #{seed}, step #{step}")
          strays += doubts.first.first.size

          # Typing in one file, without a look at the others.
          project = workspace.project(allow_errors: :stale)
          name = names.sample(random: typing)
          overlay["#{name}.rb"] = workspace.open("#{name}.rb", random_file(typing, name))
          next unless (project = project.edited("#{name}.rb", overlay["#{name}.rb"]))

          replaced += 1
          full = Declscope::Analysis.new(Declscope::Project.new(root:, overlay:), fixes: :directives)
          assert_equal outcome(full), outcome(workspace.analyze(project)), "seed #{seed}, step #{step}, typing"
        end
      end
    end
    assert_operator seen, :>, 100
    assert_operator strays, :>, 100
    assert_operator replaced, :>, 20
  end

  def test_a_directive_may_name_the_namespace_of_a_file_that_is_left_out
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      File.write(File.join(root, "a.rb"), "class A\n  # declscope:shared(b)\n  private def one = 1\nend\n")
      workspace = Declscope::Workspace.new(root:)
      use = "class B < A\n  def run = one\nend\n"
      states = [use, "#{use}def (", nil, "# DO NOT EDIT\n#{use}", nil, "# DO NOT EDIT\n", nil, "#{use}def (", use]
      found = states.map do |text|
        text ? File.write(File.join(root, "b.rb"), text) : File.delete(File.join(root, "b.rb"))
        workspace.analysis(allow_errors: :file).diagnostics.map(&:message)
      end
      missing = 'namespace "b" in # declscope:shared(b) does not exist'
      assert_equal(states.map { |text| text ? [] : [missing] }, found.map { |messages| messages.grep(/exist/) })
      File.write(File.join(root, "b.rb"), use)
      File.write(File.join(root, ".declscope.yaml"), "filter: {omit: [b.rb]}")
      assert_empty workspace.analysis.diagnostics
    end
  end

  def test_files_that_are_not_saved_yet_are_analyzed
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      FileUtils.mkdir_p(File.join(root, "lib/vendor"))
      File.write(File.join(root, "base.rb"), "class Base\n  private def token = 1\nend\n")
      workspace = Declscope::Workspace.new(root:)
      users = -> { workspace.analysis.diagnostics.flat_map(&:related).map { |use| use[:path] }.sort }
      text = "class User < Base\n  def call = token\nend\n"
      %w[user.rb lib/user.rb lib/vendor/user.rb vendor/app/user.rb app/vendor/user.rb user.txt ../user.rb].each { |path| workspace.open(path, text) }
      assert_equal %w[app/vendor/user.rb lib/user.rb user.rb], users.call
      File.write(File.join(root, "user.rb"), text)
      assert_equal %w[app/vendor/user.rb lib/user.rb user.rb], users.call
      %w[user.rb lib/user.rb app/vendor/user.rb].each { |path| workspace.close(path) }
      assert_equal %w[user.rb], users.call
    end
  end

  def test_a_namespace_in_a_directory_that_comes_and_goes
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      File.write(File.join(root, "a.rb"), "# declscope:namespace billing/tax\n\nclass A; end\n")
      workspace = Declscope::Workspace.new(root:)
      messages = -> { workspace.analysis.diagnostics.map(&:message) }
      assert_equal ['namespace "billing/tax" names a directory that does not exist'], messages.call
      Dir.mkdir(File.join(root, "billing"))
      assert_empty messages.call
      Dir.rmdir(File.join(root, "billing"))
      assert_equal 1, messages.call.size
      File.write(File.join(root, "a.rb"), "class A; end\n")
      workspace.open("new/b.rb", "# declscope:namespace c\n\nclass B; end\n")
      assert_empty messages.call
    end
  end

  # Each edit reaches a file other than the edited one without changing which uses exist there.
  REACHING_EDITS = {
    "a symbol has the name" => [
      { "a.rb" => "class A\n  # declscope:shared\n  private def m = 1\nend" }, { "b.rb" => "p :m" }
    ],
    "another class has the constant" => [
      { "a.rb" => "class A\n  X = 1\n  private_constant :X\n  def go = X\nend" }, { "b.rb" => "class B; X = 1; end" }
    ],
    "another file hides the method" => [
      { "a.rb" => "class A; def m = 1; end", "b.rb" => "class B < A; def go = m; end" }, { "c.rb" => "class A; private :m; end" }
    ],
    "a class with dynamic calls gets a superclass" => [
      { "a.rb" => "class A\n  # declscope:shared\n  private def m = 1\nend", "b.rb" => "class B; def call(x) = send(x); end" },
      { "b.rb" => "class B < A; def call(x) = send(x); end" }
    ],
    "a constant path starts from a class that appears" => [
      { "a.rb" => "class Part; X = 1; private_constant :X; end", "b.rb" => "module M; def x = Part::X; end" }, { "c.rb" => "module M; class Part; end; end" }
    ],
    "a class has a method of the name that its instances call" => [
      { "a.rb" => "class A\n  private_class_method def self.work = 1\n  def self.run = work\nend" }, { "b.rb" => "class A; def go = work; end" }
    ],
    "a method that a gem hides is no longer called" => [
      { "x.gemspec" => "", "a.rb" => "class A\n  # @private\n  def go = 1\n  def run = 1\nend\n", "b.rb" => "class B; def call(a) = a.go; end\n" },
      { "b.rb" => "class B; def call(a) = a.run; end\n" }
    ],
    "a superclass gives a constant path another meaning" => [
      { "a.rb" => "class A; LIMIT = 1; private_constant :LIMIT; end", "b.rb" => "class B; LIMIT = 2; private_constant :LIMIT; end",
        "user.rb" => "class User; def x = Child::LIMIT; end", "child.rb" => "class Child < A; end" },
      { "child.rb" => "class Child < B; end" }
    ],
    "a user becomes a descendant" => [
      { "a.rb" => "class A; LIMIT = 1; private_constant :LIMIT; end", "user.rb" => "class User; def x = A::LIMIT; end",
        "z.rb" => "class User; end" },
      { "z.rb" => "class User < A; end" }
    ],
    "a test loses its subject" => [
      { "base.rb" => "class Base; end", "part.rb" => "# declscope:namespace base\n\nclass Part; private def m = 1; end",
        "spec/base_spec.rb" => "class BaseSpec < Part; def x = m; end" },
      { "base.rb" => nil }
    ],
    "a test gains a subject in a named namespace" => [
      { "other.rb" => "# declscope:namespace base\n\nclass Other; private def m = 1; end",
        "spec/base_spec.rb" => "class BaseSpec; include Other; def x = m; end" },
      { "base.rb" => "puts 1" }
    ],
    "the class side of an includer changes" => [
      { "m.rb" => "module M; def run = token; end", "k.rb" => "module K; private def token = 1; end",
        "a.rb" => "class A; include M; include K; end", "z.rb" => "class A; extend K; end\nclass B; include M; extend K; end" },
      { "z.rb" => "class A; extend K; end\nclass B; include M; end" }
    ],
    "a named namespace disappears" => [
      { "a.rb" => "class A\n  # declscope:shared(child)\n  private def m = 1\nend", "child.rb" => "class Child; end", "other.rb" => "class Other; end" },
      { "child.rb" => nil }
    ],
    "a test that a file calls gains a subject" => [
      { "part.rb" => "# declscope:namespace base\n\nclass Part < BaseSpec; def go = own; end", "spec/base_spec.rb" => "class BaseSpec; private def own = 1; end" },
      { "base.rb" => "puts 1" }
    ],
    "a class appears that a block runs on" => [
      { "a.rb" => "class A; private def m = 1; end", "b.rb" => "B.class_eval { define_method(:x) { m } }" }, { "z.rb" => "class B < A; end" }
    ],
    "a class appears that has dynamic calls" => [
      { "a.rb" => "class A\n  # declscope:shared\n  private def m = 1\nend", "b.rb" => "B.class_eval { define_method(:x) { |y| send(y) } }" }, { "z.rb" => "class B < A; end" }
    ],
    "an extension names two classes" => [
      { "a.rb" => "class A; private def m = 1; def go = m; end", "b.rb" => "class B; private def m = 1; def go = m; end" },
      { "ext.c" => %(rb_define_class("A", rb_cObject); rb_define_class("B", cA);) }
    ],
    "a method appears in a class that keeps its shape" => [
      { "a.rb" => "class A; end", "b.rb" => "class B < A; def x = m; end" }, { "a.rb" => "class A; private def m = 1; end" }
    ],
    "a method appears that another class has too" => [
      { "a.rb" => "class A; end", "b.rb" => "class B < A; def x = m; end", "z.rb" => "class Z; private def m = 1; end" },
      { "a.rb" => "class A; private def m = 1; end" }
    ],
    "a subclass gets a dynamic call" => [
      { "a.rb" => "class A; end", "a1.rb" => "class A\n  # declscope:shared\n  private def m = 1\nend", "a2.rb" => "class A; end",
        "b.rb" => "class B < A; def call(x) = 1; end" },
      { "b.rb" => "class B < A; def call(x) = send(x); end" }
    ],
    "a class with dynamic calls appears below one of several files" => [
      { "a.rb" => "class A; end", "a1.rb" => "class A\n  # declscope:shared\n  private def m = 1\nend", "a2.rb" => "class A; end",
        "b.rb" => "B.class_eval { define_method(:x) { |y| send(y) } }" },
      { "z.rb" => "class B < A; end" }
    ],
    "a class with calls of names that start alike appears below one of several files" => [
      { "a.rb" => "class A; end", "a1.rb" => "class A\n  # declscope:shared\n  private def mine = 1\nend", "a2.rb" => "class A; end",
        "b.rb" => "B.class_eval { define_method(:x) { |y| send(\"mi\#{y}\") } }" },
      { "z.rb" => "class B < A; end" }
    ],
    "a class appears that joins a mixin to its superclass" => [
      { "a.rb" => "class A; def go = k; end", "m.rb" => "module M; private def k = 1; end" }, { "z.rb" => "class B < A; include M; end" }
    ],
    "a class appears that takes only one of two mixins" => [
      { "a.rb" => "class A; end", "m.rb" => "module M; def go = k; end", "n.rb" => "module N; private def k = 1; end", "c.rb" => "class C; include M; include N; end" },
      { "z.rb" => "class B < A; include M; end" }
    ],
    "a class appears with a mixin from elsewhere below one" => [
      { "a.rb" => "class A\n  # declscope:shared\n  private def m = 1\nend" }, { "z.rb" => "class B < A; include Gone; end" }
    ],
    "a class appears with a mixin from elsewhere below one that hides a name" => [
      { "a.rb" => "class A\n  private def m = 1\nend", "b.rb" => "class B < A; def go = m; end" }, { "z.rb" => "class C < A; extend Gone; end" }
    ],
    "a gem becomes an application" => [
      { "x.gemspec" => "", "a.rb" => "class A\n  def seen = 1\n  def show = seen\nend\n", "b.rb" => "class B; def go(a) = a.show; end\n" },
      { "x.gemspec" => nil, "b.rb" => "class B; def go(a) = a.show; def on(a) = a.show; end\n" }
    ],
    "a directory gets a second namespace" => [
      { ".declscope.yaml" => "rules: {naming: {qualify: ondemand}}", "a.rb" => "class Other; private def m = 1; end" },
      { "b.rb" => "class B; end" }
    ],
    "a test whose text is to change gains a subject" => [
      { "part.rb" => "# declscope:namespace base\n\nclass Part; private def m = 1; end",
        "spec/base_spec.rb" => "class BaseSpec < Part\n  def x = m\n  private def own = 1\nend", "spec/other_spec.rb" => "class OtherSpec < BaseSpec; def go = own; end" },
      { "base.rb" => "puts 1" }
    ],
    "a file takes another namespace" => [
      { "a.rb" => "class A\n  # declscope:shared(child)\n  private def m = 1\nend", "child.rb" => "class Child; end", "other.rb" => "class Other; end" },
      { "child.rb" => "# declscope:namespace part\n\nclass Child; end" }
    ],
    "a module becomes a class" => [
      { ".declscope.yaml" => "rules: {naming: {qualify: always, mixins: true}}", "m.rb" => "module M; private def x = 1; end",
        "z.rb" => "module M; end" },
      { "z.rb" => "class M; end" }
    ],
    "an includer becomes a class" => [
      { "sign.rb" => "module Sign; private def token = 1; end", "bill.rb" => "module Bill; def run = token; end",
        "a.rb" => "class A; include Sign; include Bill; end", "z.rb" => "module Z; include Bill; end" },
      { "z.rb" => "class Z; include Bill; end" }
    ],
    "a subclass with dynamic calls appears" => [
      { "a.rb" => "class A\n  # declscope:shared\n  private def m = 1\nend", "b.rb" => "class B; def call(x) = send(x); end",
        "z.rb" => "class B; end" },
      { "z.rb" => "class B < A; end" }
    ],
    "an overridden method loses its caller" => [
      { "a.rb" => "class A; private def m = 1; end", "run.rb" => "class A; def run = m; end",
        "b.rb" => "class B < A\n  # declscope:shared(ancestors)\n  private def m = 2\nend" },
      { "run.rb" => "class A; def run = 1; end" }
    ],
    "an overridden method disappears" => [
      { "a.rb" => "class A; private def m = 1; end", "run.rb" => "class A; def run = 1; end",
        "b.rb" => "class B < A\n  # declscope:shared\n  private def m = 2\nend", "c.rb" => "class A; def go = m; end" },
      { "a.rb" => nil }
    ]
  }.freeze

  def test_edits_that_reach_other_files
    REACHING_EDITS.each do |name, (files, edit)|
      Dir.mktmpdir do |dir|
        root = File.realpath(dir)
        Dir.mkdir(File.join(root, "spec"))
        write = lambda do |contents|
          contents.each do |path, text|
            full = File.join(root, path)
            text ? File.write(full, text) : File.delete(full)
          end
        end
        # Of two namespaces a third is no news, which alone would have all files checked again.
        write.call("pad.rb" => "1\n", "wad.rb" => "1\n", "spec/pad_spec.rb" => "1\n", "spec/wad_spec.rb" => "1\n") unless name.include?("second namespace")
        write.call(files)
        workspace = Declscope::Workspace.new(root:)
        before = outcome(workspace.analysis)
        modes = [{ shrink: :only }, { dead: true }, {}]
        earlier = modes.map { |mode| Declscope::Analysis.new(workspace.project, **mode).tap(&:diagnostics) }
        write.call(edit)
        full = outcome(Declscope::Analysis.new(Declscope::Project.new(root:), fixes: :directives))
        refute_equal before, full, "#{name}: the edit changes nothing"
        assert_equal full, outcome(workspace.analysis), name
        modes.zip(earlier) do |mode, analysis|
          project = workspace.project
          assert_equal(*[Declscope::Analysis.new(project, **mode, fixes: false), analysis.before(project)].map { |found| found.diagnostics.map(&:as_json) }, "#{name} #{mode}")
        end
        # And back.
        edit.each_key { |path| write.call(path => files[path]) }
        assert_equal before, outcome(workspace.analysis), name
      end
    end
  end

  def test_records_of_a_run_that_come_and_go
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      write = ->(path, text) { File.write(File.join(root, path), text) }
      write.call("a.rb", "class A\n  private def one = 1\n  private def two = 2\nend\n")
      write.call("b.rb", "class B\n  def go(name) = A.new.send(name)\nend\n")
      FileUtils.mkdir_p(File.join(root, "tmp/declscope"))
      trace = lambda do |name|
        files = %w[a.rb b.rb].to_h { |path| [path, Digest::SHA256.file(File.join(root, path)).hexdigest] }
        write.call("tmp/declscope/trace.json", JSON.generate(version: 1, files:, calls: [["b.rb", 2, "A", name, "instance"]]))
      end
      workspace = Declscope::Workspace.new(root:)
      states = [
        [-> {}, []], [-> { trace.call("one") }, ["method A#one"]], [-> { trace.call("two") }, ["method A#two"]],
        [-> { write.call("b.rb", "class B\n  def go(name) = A.new.send(name) # changed\nend\n") }, []],
        [-> { trace.call("one") }, ["method A#one"]], [-> { File.delete(File.join(root, "tmp/declscope/trace.json")) }, []]
      ]
      states.each do |change, expected|
        change.call
        analysis = workspace.analysis
        assert_equal expected, analysis.diagnostics.map { |d| d.as_json[:declaration] }
        assert_equal outcome(Declscope::Analysis.new(Declscope::Project.new(root:), fixes: :directives)), outcome(analysis)
      end
    end
  end

  def test_an_analysis_that_was_interrupted_starts_afresh
    Dir.mktmpdir do |root|
      File.write(File.join(root, "a.rb"), "class A\n  private def work = 1\nend\n")
      File.write(File.join(root, "b.rb"), "class B < A\nend\n")
      workspace = Declscope::Workspace.new(root:)
      assert_empty workspace.analysis.diagnostics
      analysis = workspace.analysis
      trace = File.join(root, "tmp/declscope/trace.json")
      FileUtils.mkdir_p(File.dirname(trace))
      [-> { File.write(File.join(root, "b.rb"), "class B < A\n  def run = work\nend\n") },
       -> { File.write(trace, JSON.generate(version: 1, files: {}, calls: [])) }, -> { File.delete(trace) }].each do |change|
        change.call
        analysis.stub(:refresh, ->(*) { raise Interrupt }) { assert_raises(Interrupt) { workspace.analysis } }
        assert_equal 1, workspace.analysis.diagnostics.size
      end
      # Only a trace knows of this call.
      code = "class B < A\n  def run = send(:wo.to_s + 'rk')\nend\n"
      File.write(File.join(root, "b.rb"), code)
      File.write(trace, JSON.generate(version: 1, files: { "b.rb" => Digest::SHA256.hexdigest(code) }, calls: [["b.rb", 2, "A", "work", "instance"]]))
      assert_equal 1, workspace.analysis.diagnostics.size
      File.delete(trace)
      Declscope::Index.stub(:new, ->(*, **) { raise Interrupt }) { assert_raises(Interrupt) { workspace.analysis } }
      assert_empty workspace.analysis.diagnostics
    end
  end

  def test_a_package_that_a_filter_empties_is_a_finding_in_order
    Dir.mktmpdir do |root|
      Dir.mkdir(File.join(root, "a"))
      { ".declscope.yaml" => "filter: {only: [b.rb, c.rb]}", "a/.declscope.yaml" => 'filter: {only: ["*.rb"]}', "a/a.rb" => "",
        "b.rb" => "class B\n  private def work = 1\nend\n", "c.rb" => "class C < B; def run = work; end\n" }.each do |path, text|
        File.write(File.join(root, path), text)
      end
      found = Declscope::Workspace.new(root:).analysis.diagnostics
      assert_equal [["a/a.rb", 1, 1, "filter"], ["b.rb", 2, 15, "boundary"]], found.map { |d| [d.path, d.line, d.column, d.rule] }
    end
  end

  def test_analyses_of_other_kinds_start_afresh
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      files = { ".declscope.yaml" => "rules: {naming: {qualify: always, fix: true}}\n", ".declscope-baseline.yaml" => %(packages: { ".": { boundary: { a: ["A#work"] } } }\n),
                "a.rb" => "class A\n  private def work = 1\n  # declscope:shared\n  private def rest = work\n  private def lone = 1\n  private def far = 1\n  def seen = 1\n  def show = seen\nend\n",
                "c.rb" => "class B < A\n  private def run = [work, rest, show, far]\n  def open = run\nend\n" }
      files.each { |name, text| File.write(File.join(root, name), text) }
      workspace = Declscope::Workspace.new(root:)
      kinds = [{}, { dead: true }, { shrink: true }, { shrink: :only }, { baseline: false }, { fixes: true }, { fixes: false }]
      found = kinds.map do |options|
        workspace.analysis
        outcome(workspace.analyze(workspace.project, **options)).tap { |own| assert_equal outcome(Declscope::Analysis.new(workspace.project, fixes: :directives, **options)), own, options.to_s }
      end
      assert_equal kinds.size, found.uniq.size
    end
  end

  def test_a_new_name_that_another_file_proposes_too
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      { ".declscope.yaml" => "rules: {naming: {qualify: always, fix: true}}", "odd.rb" => "class A; private def new_own = 1; def go = new_own; end",
        "odd_new.rb" => "class B; end" }.each { |path, text| File.write(File.join(root, path), text) }
      workspace = Declscope::Workspace.new(root:)
      analysis = Declscope::Analysis.new(workspace.project)
      { "class B; private def own = 1; def run = own; end" => 1, "class B; private def owned = 1; def run = owned; end" => 2 }.each do |code, count|
        analysis.diagnostics
        File.write(File.join(root, "odd_new.rb"), code)
        project = workspace.project
        found = [Declscope::Analysis.new(project), analysis.update(project)].map { |now| now.diagnostics.map { |finding| [finding.path, finding.edits.map(&:text)] } }
        assert_equal(*found, code)
        assert_equal count, found.first.count { |_, edits| edits.any? }, code
      end
    end
  end

  def test_a_copy_of_an_index_knows_its_own_declarations
    Dir.mktmpdir do |root|
      File.write(File.join(root, "a.rb"), "class A\n  private def work = 1\n  def go = [work, work]\nend\n")
      index = Declscope::Analysis.new(Declscope::Project.new(root:)).index.tap(&:declarations)
      assert_equal [[2, 0]] * 2, [index, index.dup].map { |copy| copy.declarations.select { |decl| decl.kind == :method }.map { |decl| copy.uses(decl).size } }
    end
  end

  # These read what no part of the index tells.
  def test_earlier_findings_that_depend_on_other_files_as_a_whole
    code = "class A\n  private def odd_spare = 1\n  def odd_open = 1\n  def go = odd_open\nend\n"
    { { dead: true } => { "b.rb" => "# odd_spare\n" }, { shrink: :only } => { "x.gemspec" => "1\n" } }.each do |mode, edit|
      Dir.mktmpdir do |dir|
        root = File.realpath(dir)
        { "a.rb" => code, "b.rb" => "# none\n", "Gemfile" => "" }.each { |path, text| File.write(File.join(root, path), text) }
        workspace = Declscope::Workspace.new(root:)
        analysis = Declscope::Analysis.new(workspace.project, **mode)
        refute_empty analysis.diagnostics, mode
        edit.each { |path, text| File.write(File.join(root, path), text) }
        project = workspace.project
        assert_equal [[], []], [Declscope::Analysis.new(project, **mode), analysis.before(project)].map { |now| now.diagnostics.map(&:message) }, mode
      end
    end
  end

  # Code out of sight may use a name once a class below the declaration takes something unknown.
  def test_a_name_that_can_no_longer_be_changed
    { "class B < A; end" => 1, "class B < A; include Gone; end" => 0, "class B < A; extend Gone; end" => 0 }.each do |code, count|
      Dir.mktmpdir do |dir|
        root = File.realpath(dir)
        { ".declscope.yaml" => "rules: {naming: {qualify: always, fix: true}}", "other.rb" => "class A; private def own = 1; def go = own; end",
          "pad.rb" => "1", "wad.rb" => "1" }.each { |path, text| File.write(File.join(root, path), text) }
        analysis = Declscope::Analysis.new(Declscope::Project.new(root:))
        assert_equal [1], analysis.diagnostics.map { |finding| finding.edits.size }.map { |size| [size, 1].min }
        File.write(File.join(root, "z.rb"), code)
        project = Declscope::Project.new(root:)
        found = [analysis.update(project), Declscope::Analysis.new(project)].map { |now| now.diagnostics.map { |finding| [finding.edits.size, 1].min } }
        assert_equal [[count], [count]], found, code
      end
    end
  end

  def test_what_becomes_unused_with_what_uses_it
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      write = ->(name, text) { File.write(File.join(root, name), text) }
      write.call("a.rb", "class A\n  private def ripen_quince = peel_quince\nend\n")
      write.call("b.rb", "class A\n  private def peel_quince = 1\nend\n")
      write.call("c.rb", "class A\n  def run = ripen_quince\nend\n")
      workspace = Declscope::Workspace.new(root:)
      analysis = Declscope::Analysis.new(workspace.project, dead: true)
      dead = -> { analysis.diagnostics.select { |d| d.rule == "unreferenced" }.map(&:path) }
      assert_empty dead.call
      write.call("c.rb", "class A\n  def run = 1\nend\n")
      analysis = analysis.update(workspace.project)
      assert_equal %w[a.rb b.rb], dead.call
    end
  end

  def test_what_cannot_be_read_does_not_change_the_sources
    skip if Process.uid.zero?
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      File.write(File.join(root, "a.rb"), "class A; end\n")
      workspace = Declscope::Workspace.new(root:)
      assert_empty workspace.analysis.project.skipped
      Dir.mkdir(File.join(root, "data"), 0)
      assert_equal ["data"], workspace.analysis.project.skipped.keys
    end
  end

  def test_an_unchanged_project_is_not_analyzed_again
    Dir.mktmpdir do |root|
      File.write(File.join(root, "a.rb"), "class A\n  private def work = 1\nend\n")
      File.write(File.join(root, "b.rb"), "class B < A\n  def run = work\nend\n")
      File.write(File.join(root, ".declscope-baseline.yaml"), "packages: {}\n")
      workspace = Declscope::Workspace.new(root:)
      expected = outcome(workspace.analysis)
      revision = workspace.analysis.revision
      workspace.analysis.diagnostics.each { |d| d.edits = [] }
      assert_equal expected, outcome(workspace.analysis)
      assert_equal revision, workspace.analysis.revision

      # What the sources do not hold still counts.
      assert_equal 1, workspace.analysis.diagnostics.size
      File.write(File.join(root, ".declscope-baseline.yaml"), %(packages: { ".": { boundary: { a: ["A#work"] } } }\n))
      assert_empty workspace.analysis.diagnostics
      File.write(File.join(root, "view.erb"), "<%= work %>")
      refute_equal revision, workspace.analysis.revision
      assert_equal outcome(Declscope::Analysis.new(workspace.project)), outcome(workspace.analysis)
    end
  end

  def test_files_come_and_go_in_directories_seen_before
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      write = lambda do |path, text|
        FileUtils.mkdir_p(File.dirname(File.join(root, path)))
        File.write(File.join(root, path), text)
      end
      settle = -> { [root, *Dir["#{root}/**/*"]].each { |path| File.utime(Time.now - 100, Time.now - 100, path) } }
      write.call("app/a.rb", "class A; private def m = 1; end")
      write.call("app/notes", "")
      settle.call
      workspace = Declscope::Workspace.new(root:)
      paths = -> { workspace.project.sources.map(&:path) }
      2.times { assert_equal %w[app/a.rb], paths.call }
      write.call("app/b.rb", "class B < A; def x = m; end")
      File.delete(File.join(root, "app/notes"))
      write.call("app/notes/c.rb", "class C; end")
      assert_equal %w[app/a.rb app/b.rb app/notes/c.rb], paths.call
      assert_equal 1, workspace.analysis.diagnostics.size
      settle.call
      paths.call
      write.call("app/.declscope.yaml", "filter: {omit: [b.rb]}")
      assert_equal %w[app/a.rb app/notes/c.rb], paths.call
      File.write(File.join(root, "app/a.rb"), "class A; end # longer than before")
      File.delete(File.join(root, "app/notes/c.rb"))
      assert_equal %w[app/a.rb], paths.call
      assert_empty workspace.analysis.diagnostics
    end
  end

  def test_how_many_processes_read
    many = [Etc.nprocessors, 4].min
    assert_equal [1, 1], Process.stub(:respond_to?, false) { [Declscope::Readers.count, Declscope::Readers.count(1)] }
    skip "needs fork" unless Process.respond_to?(:fork)
    assert_equal [1, many], [3_999_999, 4_000_000].map { |bytes| Declscope::Readers.count(bytes) }
    ENV["DECLSCOPE_WORKERS"] = "3"
    assert_equal 3, Declscope::Readers.count(1)
    ENV["DECLSCOPE_WORKERS"] = "many"
    assert_match(/must be a number of processes/, assert_raises(ArgumentError) { Declscope::Readers.count(1) }.message)
  ensure
    ENV.delete("DECLSCOPE_WORKERS")
  end

  def test_readers_share_the_work
    skip "needs fork" unless Process.respond_to?(:fork)
    share = ->(count, workers) { Declscope::Readers.share((1..count).to_a, workers) { |batch| [batch, Process.pid] } }
    assert_equal [[(1..9).to_a, Process.pid]], share.call(9, 1)
    { [168, 3] => 7, [3, 3] => 1, [40, 2] => 2 }.each do |(count, workers), size|
      batches, pids = share.call(count, workers).transpose
      assert_equal (1..count).each_slice(size).to_a, batches
      assert_equal [workers, false], [pids.uniq.size, pids.include?(Process.pid)]
      assert(batches.all?(&:frozen?))
      assert_raises(Errno::ECHILD) { pids.each { |pid| Process.wait(pid) } }
    end
  end

  def test_the_number_of_reader_processes_does_not_change_the_result
    skip "needs fork" unless Process.respond_to?(:fork)
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      rng = Random.new(3)
      40.times { |i| File.write(File.join(root, "file#{i}.rb"), random_file(rng, "file#{i}")) }
      File.write(File.join(root, "latin.rb"), "# encoding: iso-8859-1\nclass Latin; def x = '\xE9'; end\n".b)
      results = [1, 2, 5].map do |count|
        ENV["DECLSCOPE_WORKERS"] = count.to_s
        outcome(Declscope::Analysis.new(Declscope::Project.new(root:), fixes: :directives))
      ensure
        ENV.delete("DECLSCOPE_WORKERS")
      end
      assert_equal 1, results.uniq.size
      refute_empty results.first.first
      parent = Process.pid
      stopping = ->(args) { Process.pid != parent && args[1] == "file7.rb" ? exit!(1) : Declscope::Source.read(*args) }
      ENV["DECLSCOPE_WORKERS"] = "3"
      Declscope::Readers.stub(:attempt, stopping) do
        assert_equal results.first, outcome(Declscope::Analysis.new(Declscope::Project.new(root:), fixes: :directives))
      end
      File.write(File.join(root, "broken.rb"), "class")
      ENV["DECLSCOPE_WORKERS"] = "3"
      assert_match(/broken.rb:1/, assert_raises(Declscope::Error) { Declscope::Project.new(root:) }.message)
    ensure
      ENV.delete("DECLSCOPE_WORKERS")
    end
  end
end

class ServerTest < Minitest::Test
  EXE = File.expand_path("../exe/declscope", __dir__)

  def setup = @setting = ENV.delete("DECLSCOPE_SERVER")
  def teardown = ENV["DECLSCOPE_SERVER"] = @setting

  def test_a_ruby_without_unix_sockets
    code = 'require "socket"; %i[UNIXSocket UNIXServer].each { |name| Object.send(:remove_const, name) }; load ARGV.shift'
    _, err, status = Open3.capture3(RbConfig.ruby, "-e", code, EXE, "server")
    assert_equal [1, "declscope: server needs Unix sockets, which this Ruby does not have\n"], [status.exitstatus, err]
  end

  def test_what_a_server_answers
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      { "Gemfile" => "", "a.rb" => "class A\n  private def work = 1\nend\n", "b.rb" => "class B < A; def run = work; end\n" }
        .each { |path, text| File.write(File.join(root, path), text) }
      server = Declscope::Server.new(root)
      ask = ->(method, **params) { server.handle(JSON.generate(jsonrpc: "2.0", id: 7, method:, params:)) }
      error = ->(id, code, message) { { jsonrpc: "2.0", id:, error: { code:, message: } } }
      assert_equal error.call(7, -32_000, "this server runs #{Declscope::VERSION}"), ask.call("lsp", version: "0.0.1")
      assert_equal error.call(7, -32_601, "unknown method"), ask.call("nope")
      assert_equal({ jsonrpc: "2.0", id: 7, result: {} }, ask.call("lsp", version: Declscope::VERSION))
      ["{", '{"id": 7, "method": "lsp"}'].each { |line| assert_equal [nil, -32_700], server.handle(line).then { |answer| [answer[:id], answer.dig(:error, :code)] } }
      assert_equal({ error: "no declaration or use at a.rb:9" }, ask.call("answer", root:, name: "scope_of", arguments: { path: "a.rb", line: 9 })[:result])
      assert_equal 1, ask.call("answer", root:, name: "check", arguments: { files: ["a.rb"] }).dig(:result, :data, :findings).size
      printed = capture_io do
        found = ask.call("run", argv: ["a.rb", "--format", "github"], cwd: root)[:result]
        assert_equal [3, "", 1], [found[:status], found[:stderr], found[:stdout].lines.size]
        assert_equal [2, "", true], ask.call("run", argv: ["none.rb"], cwd: root)[:result].then { |failed| [failed[:status], failed[:stdout], failed[:stderr].start_with?("declscope: no such")] }
        puts "after"
      end
      assert_equal ["after\n", ""], printed
    end
  end

  def test_the_socket_is_for_its_user_alone_and_replaces_one_left_behind
    Dir.mktmpdir(nil, "/tmp") do |dir|
      root, before = File.realpath(dir), ENV.fetch("TMPDIR", nil)
      ENV["TMPDIR"] = root
      path = Declscope::Client.socket_path(root)
      2.times do
        ready = Queue.new
        thread = Thread.new { Declscope::Server.new(root).serve(ready: ->(at) { ready << at }) }
        assert_equal path, ready.pop
        assert_equal [0o700, 0o600], [File.dirname(path), path].map { |at| File.stat(at).mode & 0o777 }
        assert_match(/already runs/, assert_raises(Declscope::Error) { Declscope::Server.new(root).serve }.message)
        assert_equal({}, UNIXSocket.open(path) { |socket| socket.puts('{"id":1,"method":"lsp","params":{}}'); JSON.parse(socket.gets)["result"] })
        # The answer to anything else ends the conversation.
        UNIXSocket.open(path) do |socket|
          socket.puts(JSON.generate(id: 1, method: "run", params: { argv: ["--version"], cwd: root }))
          assert_equal "#{Declscope::VERSION}\n", JSON.parse(socket.gets).dig("result", "stdout")
          assert_equal "", socket.wait_readable(20) && socket.read
        end
        thread.kill.join
        refute File.exist?(path)
        # As a server does that was killed.
        UNIXServer.new(path).close
      end
    ensure
      ENV["TMPDIR"] = before
    end
  end

  def test_only_a_server_of_the_same_user_is_asked
    Dir.mktmpdir do |root|
      path = Declscope::Client.socket_path(root)
      FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
      server = UNIXServer.new(path)
      Thread.new do
        while (client = server.accept)
          client.gets
          client.puts(JSON.generate(result: { data: 1 }))
          client.close
        end
      rescue IOError
        nil
      end
      ask = -> { Declscope::Client.answer(root, "check", {}) }
      assert_equal 1, ask.call
      assert_nil File.stub(:owned?, false) { ask.call }
      ENV["DECLSCOPE_SERVER"] = "0"
      assert_nil ask.call
    ensure
      ENV["DECLSCOPE_SERVER"] = nil
      server&.close
      File.delete(path) if path && File.exist?(path)
    end
  end

  def test_cli_forwards_to_a_running_server
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      File.write(File.join(root, "Gemfile"), "")
      File.write(File.join(root, "a.rb"), "class A\n  private def work = 1\nend\n")
      File.write(File.join(root, "b.rb"), "class B < A; def run = work; end\n")
      env = { "DECLSCOPE_SERVER" => nil }
      reader, writer = IO.pipe
      pid = spawn(env, RbConfig.ruby, EXE, "server", chdir: root, err: writer)
      writer.close
      assert_match(/serving/, reader.gets)
      begin
        out, _, status = Open3.capture3(env, RbConfig.ruby, EXE, "--format", "json", chdir: root)
        assert_equal 3, status.exitstatus
        assert_equal "A#work", JSON.parse(out).dig("findings", 0, "declaration").split.last
        File.write(File.join(root, "b.rb"), "class B; end\n")
        _, _, status = Open3.capture3(env, RbConfig.ruby, EXE, chdir: root)
        assert_equal 0, status.exitstatus
        socket = Declscope::Client.socket_path(root)
        assert File.socket?(socket)
        response = UNIXSocket.open(socket) { |s| s.puts("{}"); JSON.parse(s.gets) }
        assert response["error"]
        _, err, status = Open3.capture3(env, RbConfig.ruby, EXE, "server", chdir: root)
        assert_equal [1, "declscope: a server already runs for #{root}\n"], [status.exitstatus, err]
        assert Declscope::Client.answer(root, "check", { files: ["b.rb"] })
        Dir.mkdir(sub = File.join(root, "sub"))
        File.write(File.join(sub, "own.yaml"), "rules: {boundary: off}")
        File.write(File.join(root, "b.rb"), "class B < A; def run = work; end\n")
        statuses = [[], %w[.. --config own.yaml]].map do |argv|
          Dir.chdir(sub) { Declscope::Client.forward(["..", *argv], root:, out: StringIO.new, err: StringIO.new) }
        end
        assert_equal [3, 0], statuses
        File.write(File.join(root, "bad.rb"), "class (")
        File.write(File.join(root, "other.rb"), "class C; private def own = 1; def go = own; end\n")
        File.write(File.join(root, ".declscope.yaml"), "rules: {naming: {qualify: always}}")
        [%w[contract a.rb], %w[map A], %w[explain A#work], %w[inspect .], %w[inspect . --format json]].each do |command|
          answers = [nil, "0"].map do |setting|
            Open3.capture3({ "DECLSCOPE_SERVER" => setting }, RbConfig.ruby, EXE, *command, "--allow-errors", chdir: root)
          end
          assert_equal(*answers.map { |out, err, status| [out, err, status.exitstatus] })
          assert_includes answers.first[1], "left out bad.rb:1"
        end
      ensure
        Process.kill("TERM", pid)
        Process.wait(pid)
      end
      refute File.exist?(Declscope::Client.socket_path(root))
    end
  end

  def test_an_editor_an_agent_and_the_cli_share_a_server
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      File.write(File.join(root, "Gemfile"), "")
      File.write(File.join(root, "a.rb"), "class A\n  private def work = 1\nend\n")
      File.write(File.join(root, "b.rb"), "class B; end\n")
      ready = Queue.new
      thread = Thread.new { Declscope::Server.new(root).serve(ready: ->(path) { ready << path }) }
      ready.pop
      input, editor = IO.pipe
      screen, output = IO.pipe
      session = Thread.new { Declscope::Client.attach(input:, output:, root:) }
      send = ->(message) { JSON.generate(message).then { |body| editor.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}") } }
      receive = -> { JSON.parse(screen.read(screen.gets[/\d+/].to_i.tap { screen.gets })) }
      uri = "file://#{root}/b.rb"
      send.call(jsonrpc: "2.0", id: 1, method: "initialize", params: { rootUri: "file://#{root}", capabilities: {} })
      assert_equal "declscope", receive.call.dig("result", "serverInfo", "name")
      send.call(jsonrpc: "2.0", method: "textDocument/didOpen",
                params: { textDocument: { uri:, text: "class B < A; def run = work; end\n" } })
      published = Array.new(2) { receive.call["params"] }.to_h { |params| [File.basename(params["uri"]), params["diagnostics"].map { |d| d["severity"] }] }
      assert_equal({ "a.rb" => [1], "b.rb" => [3] }, published)

      # The unsaved buffer stays with the editor.
      assert_empty Declscope::Client.answer(root, "check", { files: ["b.rb"] })["findings"]
      _, _, status = Open3.capture3({ "DECLSCOPE_SERVER" => nil }, RbConfig.ruby, EXE, chdir: root)
      assert_equal 0, status.exitstatus
      send.call(jsonrpc: "2.0", id: 2, method: "textDocument/hover",
                params: { textDocument: { uri: }, position: { line: 0, character: 24 } })
      assert_includes receive.call.dig("result", "contents", "value"), "relation: descendants"

      error = assert_raises(ArgumentError) { Declscope::Client.answer(root, "scope_of", { path: "b.rb", line: 9 }) }
      assert_equal "no declaration or use at b.rb:9", error.message
      send.call(jsonrpc: "2.0", method: "exit")
      assert_equal true, session.value
    ensure
      thread&.kill&.join
      [input, editor, screen, output].compact.each(&:close)
    end
  end
end
