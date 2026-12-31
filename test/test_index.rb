# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "json"
require "prism"
require_relative "../lib/declscope"

class IndexTest < Minitest::Test
  Source = Struct.new(:path, :content, :result, :config) do
    def test? = false
    def serves?(_) = true
    def script? = false
    def packs = Declscope::Packs.for(config)
    def identity = [".", path]
    def facts = @facts ||= Declscope::Index::Facts.collect(self)
  end

  def build(*files, possible_names: [])
    sources = files.each_with_index.map do |content, i|
      result = Prism.parse(content)
      assert result.success?, result.errors.map(&:message).join(", ")
      Source.new("#{i}.rb", content, result, {"uses" => {"callbacks" => ["register"], "blocks" => ["expose"]}})
    end
    @index = Declscope::Index.new(sources, excluded: { "view.erb" => possible_names })
  end

  # What one file says, as text: names for the kinds of facts that hold only those.
  def facts(code)
    build(code)
    facts = @index.file("0.rb").facts
    declared = facts.members.flat_map do |(owner, _, name), events|
      events.filter_map { |event, decl| "#{decl.visibility} #{owner}#{decl.level == :singleton ? "." : "#"}#{name}" if event == :declare }
    end
    uses = facts.references.map { |ref| "#{ref.owner}#{ref.level == :singleton ? "." : "#"}#{ref.name}#{" #{ref.via}" if ref.via}" }
    { declared:, uses:, possible: facts.possible.to_a, called: facts.called, dynamic: facts.dynamic.to_a, blocked: facts.blocked.map(&:last),
      reserved: facts.reserved.to_a, modules: facts.modules.map(&:first), scattered: facts.scattered.map(&:first), edges: facts.edges.map { |owner, kind, raw| [owner, kind, raw] }, prefixes: facts.prefixes.to_a }
  end

  # Each code with facts that it must have, and after :no those that it must not have. Under :declared are all.
  FACTS = {
    "one = 1" => { reserved: %w[one] },
    "class A; one = 1; end" => { reserved: %w[one] },
    "X = Class.new { one = 1 }" => { reserved: %w[one] },
    "A.class_eval { one = 1 }" => { reserved: %w[one] },
    "module M; def self.included(base) = base.class_eval { one = 1 }; end" => { reserved: %w[base one] },
    "class A; private; singleton_class.attr_reader :size; end" => { declared: ["public .A", "public A.size"] },
    "class A; def go = extend(Tools); end" => { scattered: %w[Tools] },
    "class A; def go = work(Tools); end" => { scattered: [], uses: %w[A.Tools] },
    "class A; def go = Other.include(Tools); end" => { scattered: %w[Tools], edges: [] },
    "class A; alias a b; end" => { possible: %w[a], uses: ["A#b symbol"] },
    "class A; alias_method :a, :b; end" => { possible: %w[a], uses: ["A#b symbol"] },
    "class A; alias_method name, :b; end" => { uses: ["A.name", "A#b symbol"], declared: ["public .A"] },
    "class A; define_method(name) { 1 }; end" => { uses: ["A.name"], declared: ["public .A"] },
    "class A; attr_reader fields; end" => { uses: ["A.fields"], declared: ["public .A"] },
    "class A; def go = self.size += 1; end" => { uses: ["A#size", "A#size="], blocked: %w[size size=] },
    "class A; def go = run { |x = work| x }; end" => { uses: ["A#work"], reserved: %w[x] },
    "p \"\\xFF.work\"" => { possible: [] },
    "X = Struct.new(:a)" => { edges: [["X", :superclass, "Struct"]] },
    # What the bundled packs say.
    "class A; validate :work, if: :help; end" => { uses: ["A#work symbol", "A#help symbol"] },
    "class A; validates :name, unless: :help; end" => { uses: ["A#help symbol"], possible: %w[name], no: { uses: ["A#name symbol"] } },
    "class A; helper_method :work; layout :help; periodically :more, every: 1; end" => { uses: ["A#work symbol", "A#help symbol", "A#more symbol"] },
    "class A; rate_limit to: :work, by: -> { help }, with: :more; allow_browser block: :rest; end" => { uses: ["A#work symbol", "A#help block", "A#more symbol", "A#rest symbol"] },
    "class A; default from: -> { work }, to: proc { help }, cc: lambda { more }, bcc: ::Proc.new { rest }; end" => { uses: ["A#work block", "A#help block", "A#more block", "A#rest block"] },
    "class A; default from: Other.new { work }, to: proc(&help), cc: Proc.wrap { more }, bcc: run { rest }; end" => { possible: %w[work more rest], no: { uses: ["A#work block", "A#more block", "A#rest block"] } },
    "class A; etag { work }; initializer(:x) { help }; queue_as { more }; end" => { uses: ["A#work block", "A#help block", "A#more block"] },
    "class A; retry_on Err, if: :help; discard_on Err, unless: :more; end" => { uses: ["A#help symbol", "A#more symbol"] },
    "class A; skip_before_action :work, if: :help; end" => { uses: ["A#work symbol", "A#help symbol"] },
    "class A; set_callback :save, :before, :work, if: :help; end" => { uses: ["A#work symbol", "A#help symbol"] },
    "def work = 1; def self.help = 1; task(:x) { work; help; more; @work }" => { uses: ["Object#work"], possible: %w[help more @work], no: { possible: %w[work] } },
    "def work = 1; class A; run { work }; end" => { possible: %w[work], no: { uses: ["A.work"] } },
    "class A; setup :work; teardown :help; end" => { uses: ["A#work symbol", "A#help symbol"] },
    "class A; within { register(:work) { register :help; before_save :more } }; end" => { uses: ["A#work symbol", "A#help symbol"], possible: %w[more], no: { uses: ["A#more symbol"] } },
    "class A; expose(:x) { work }; expose :y, if: -> { help }, as: name; expose(proc { more }); end" => { uses: ["A#work block", "A#help block", "A.name", "A#more block"] },
    "class A; other.expose :x, if: -> { help }; other.expose { work }; end" => { possible: %w[help work], no: { uses: ["A#help block", "A#work block"] } },
    "class A; Class.new { register :work }; end" => { possible: %w[work], no: { uses: ["A#work symbol"] } },
    "class A; def go = within { register :work }; end" => { possible: %w[work], no: { uses: ["A#work symbol"] } },
    "class A; with_options(if: :help) { validate :work }; end" => { uses: ["A#work symbol", "A#help symbol"] },
    "class A; rescue_from Err, with: :help; end" => { uses: ["A#help symbol"] },
    "class A; delegate_missing_to :work; end" => { uses: ["A#work symbol"] },
    "class A; delegate :size, to: :help, private: true; end" => { uses: ["A#help symbol"], declared: ["public .A", "private A#size"] },
    "class A; delegate :size, to: :help; end" => { declared: ["public .A", "public A#size"] },
    "class A; def_delegator :work, :size; end" => { uses: ["A#work symbol"], possible: %w[size], no: { uses: ["A#size symbol"] } },
    "class A; validate { help }; around_save { more }; end" => { uses: ["A#help block", "A#more block"] },
    "class A; [1].each { help }; end" => { uses: ["A.help"] },
    "class A; Class.new { help }; end" => { possible: %w[help], no: { uses: ["A.help"] } },
    "class A; describe(:x) { help }; end" => { possible: %w[help], no: { uses: ["A.help"] } },
    "A.register(B)" => { edges: [], scattered: [] },
    "class A; define_method(:x) { class << self; def low = 1; end }; end" => { declared: ["public .A", "public A#x"] },
    "class A; define_method(:x) { class << self; work; end }; end" => { possible: %w[work], no: { uses: ["A.work"] } },
    "module M; def self.included(base) = base.send(:register, Tools); end" => { edges: [] },
    "class << Other; end" => { uses: ["Object.Other"] },
    "class A; class << A; end; end" => { uses: ["A.A"] },
    "class A; def go = send(Tools); end" => { scattered: [] },
    "module M; def self.included(base) = base.register(Tools); end" => { edges: [] },
    "module M; def self.included(base) = base.tap { work }; end" => { uses: ["M.work"] },
    "module M; def self.included(base) = base.class_eval(work); end" => { uses: ["M.work"] },
    "class A; alias_method :a, other; end" => { uses: ["A.other"], declared: ["public .A"] },
    "A.send(:include, B)" => { edges: [[["A"], :include, "B"]] },
    "A.helpers.include(M)" => { edges: [], scattered: %w[M] },
    "A.singleton_class.include(M)" => { edges: [[["A"], :extend, "M"]] },
    "class A; def go = send(:work, :size); end" => { possible: %w[size], no: { possible: %w[@size] } },
    "class A; def go(other) = other.mattr_accessor(:size); end" => { possible: %w[size @size @@size] },
    "module M; def self.included(base) = base.each { def go = 1 }; end" => { no: { declared: ["public M#go"] } },
    "module M; def self.included(base) = [base].include(Tools); end" => { scattered: %w[Tools], edges: [] },
    "[A, B].each { |(a, b)| a }" => { uses: %w[Object.A Object.B] },
    "class A; delegate :size, to: :list; end" => { blocked: %w[size] },
    "class << helper(1); end" => { uses: ["Object#helper"] },
    "class A; before_save { class << self; def go = work; end }; end" => { possible: %w[work], no: { uses: ["A.work", "A#work"] } },
    "class A; def self.go; class << self; private; def run = 1; end; end; end" => { declared: ["public .A", "public A.go", "private A.run"] },
    "class A; def go; def self.run = 1; end; end" => { possible: %w[run], no: { declared: ["public A.run"] } },
    "class A; def method_missing(...) = 1; end" => { no: { dynamic: [["A", :all]] } },
    'class A; def go(x) = send("get_#{x}") + send(:"#{x}!") + send("#{x}") + public_send("a#{x}b#{x}c"); end' =>
      { dynamic: [["A", :method, "get_", ""], ["A", :method, "", "!"], ["A", :method], ["A", :public_method, "a", "c"]] },
    "def self.run = 1" => { declared: ["public Object.run"], no: { possible: %w[run] } },
    "class A; def go(x = work) = 1; end" => { uses: ["A#work"], reserved: %w[x] },
    "class A; def go; alias a b; end; end" => { uses: ["A#b symbol"], no: { declared: ["public A#a"] } },
    "class A; run { alias a b }; end" => { no: { declared: ["public A#a"] } },
    "class A; tap { |one = help| alias a b; before_save :work }; end" => { declared: ["public .A", "public A#a"], uses: ["A.help", "A#b symbol", "A#work symbol"], reserved: %w[one] },
    "class A; def go = tap { before_save :work }; end" => { possible: %w[work], no: { uses: ["A#work symbol"] } },
    "class A; def go(other) = other.size += 1; end" => { called: [["size", 1], ["size=", 1]] },
    "class A; run { |one| two = one }; end" => { reserved: %w[one two] },
    "class A; [B, C].each { |mod| work }; end" => { uses: ["A.work"], no: { possible: %w[work] } },
    "module M; private; included do; def go = 1; end; end" => { declared: ["public .M", "public M#go"] },
    'run("  work(#{x})", "in file(s) or (rest) of box(es) by Order(1)")' => { possible: %w[work], no: { possible: %w[file rest box rder] } },
    "run('work', 'at rest', 'Item.new')" => { possible: %w[work new], no: { possible: %w[rest] } },
    "class A; def go = B::C::D; end" => { uses: %w[A.B::C::D A.B::C A.B], prefixes: %w[B C] },
    "A::B = 1" => { uses: %w[Object.A] },
    "class run::Part < Base; def go = work; end" => { uses: ["Object.Base"], possible: %w[work], modules: [] },
    "describe { X = Class.new { def go = 1 } }" => { modules: [] },
    "class A; X = Class.new(Base) { def go = 1 }; end" => { modules: %w[A A::X], uses: %w[A.Class A::X.Base], possible: %w[new], declared: ["public .A", "public A.X", "public A::X#go"] },
    "class A; alias_method :one; end" => { uses: [] },
    "class A; include Tools.with(Extra); end" => { scattered: %w[Tools Extra] },
    "class A; def go = 1; define_method(:go) {}; private :run; define_method(:run) {}; end" => { declared: ["public .A", "public A#go", "public A#run"], blocked: %w[run] },
    "class A; B.define_method(:x) { work }; define_method(:y) { rest }; end" => { possible: %w[work], uses: ["A.B", "A#rest block"] },
    "class A; def go = define_method(:x) { work }; end" => { possible: %w[work] },
    "class A; def go = send(:work, :rest); end" => { uses: ["A#work reflection"], possible: %w[rest] },
    "class A; delegate :size, to: 'a.b', prefix: true; end" => { declared: ["public .A"] },
    "class A; delegate :size, 'to' => :list, **{}; end" => { declared: ["public .A", "public A#size"] }
  }.freeze

  def test_what_a_file_says
    FACTS.each do |code, expected|
      found = facts(code)
      expected.fetch(:no, {}).each { |kind, names| assert_empty found[kind].to_a & names, "#{kind} of #{code}" }
      assert_equal expected[:declared].sort, found[:declared].sort, code if expected[:declared]
      expected.except(:no, :declared).each do |kind, names|
        names.empty? ? assert_empty(found[kind], "#{kind} of #{code}") : assert_empty(names - found[kind].to_a, "#{kind} of #{code}: #{found[kind]}")
      end
    end
    build("class A\n  X = Struct.new(:a) do\n    def b = 1\n  end\nend")
    assert_equal [["A::X", 2], ["A", 1]], declaration("A::X", "b").parents
  end

  def test_macros_called_on_the_singleton_class
    build(<<~CODE)
      module Shared; def helper = 1; end
      class Box
        singleton_class.attr_accessor :size
        singleton_class.include Shared
        def self.open = [size, helper]
        def self.hidden = 1
        singleton_class.private :hidden
      end
    CODE
    assert_equal :public, declaration("Box", "size", :singleton).visibility
    assert_equal :private, declaration("Box", "hidden", :singleton).visibility
    assert_equal 1, @index.uses(declaration("Box", "size", :singleton)).size
    assert_equal 1, @index.uses(declaration("Shared", "helper")).size
  end

  def declaration(owner, name, level = :instance)
    @index.declarations.find { |d| d.owner == owner && d.name == name && d.level == level } ||
      flunk("missing #{owner} #{level} #{name}")
  end

  def callers(...)
    @index.uses(declaration(...)).map(&:owner)
  end

  ORACLE = <<~'CHILD'
    require "json"
    source, names, methods = JSON.parse($stdin.read)
    eval(source, TOPLEVEL_BINDING)
    puts JSON.generate(names.to_h do |name|
      mod = Object.const_get(name)
      [name, [
        mod.ancestors.filter_map(&:name) & names,
        mod.private_instance_methods(false).map(&:to_s).sort - ["initialize"],
        methods.fetch(name, []).map { |m| mod.instance_method(m).owner.name }
      ]]
    end)
  CHILD

  def compare_with_ruby(source, names, methods)
    data = JSON.generate([source, names, methods])
    output, status = Open3.capture2(RbConfig.ruby, "-e", ORACLE, stdin_data: data)
    assert status.success?
    privates = @index.declarations.group_by(&:owner)
    JSON.parse(output).each do |name, (ancestors, private_names, owners)|
      assert_equal ancestors, @index.ancestors(name), name
      actual = privates.fetch(name, []).select do |d|
        d.kind == :method && d.level == :instance && d.visibility == :private
      end
      assert_equal private_names, actual.map(&:name).sort, name
      methods.fetch(name, []).zip(owners).each do |method, owner|
        assert_includes callers(owner, method), name
      end
    end
  end

  def test_a_superclass_with_the_name_of_the_class
    build("class Dumper; private def quote = 1; end",
          "module MySQL; class Dumper < Dumper; def dump = quote; end; end")
    assert_equal %w[MySQL::Dumper Dumper], @index.ancestors("MySQL::Dumper").first(2)
    assert_equal ["MySQL::Dumper"], callers("Dumper", "quote")
  end

  def test_constants_that_ancestors_define
    source = <<~'RUBY'
      module Drag; end
      module Grip; HOLD = 0; end
      module Shop
        class Node
          module Drag; private def drag = 1; end
          class Part; private def assemble = 1; end
          LIMIT = 1
        end
        module Holder; module Grip; HOLD = 1; private def grip = 1; end; end
        module Front; module Grip; HOLD = 2; private def grip = 2; end; end
      end
      class Shop::Chrome < Shop::Node
        include Drag
        include Shop::Holder
        class Wheel < Part; def run = assemble; end
        def run = drag
      end
      class Shop::Edge < Shop::Chrome
        include Grip
        def run = grip
        def limit = Grip::HOLD
      end
      class Shop::Brim < Shop::Node
        include Shop::Holder
        prepend Shop::Front
      end
      class Shop::Rim < Shop::Brim
        include Grip
        def run = grip
        def limit = Grip::HOLD
      end
    RUBY
    build(source)
    names = %w[Shop::Node Shop::Node::Drag Shop::Node::Part Shop::Holder Shop::Holder::Grip Shop::Chrome Shop::Chrome::Wheel Shop::Edge
               Shop::Front Shop::Front::Grip Shop::Brim Shop::Rim]
    compare_with_ruby(source, names, "Shop::Chrome" => %w[drag], "Shop::Chrome::Wheel" => %w[assemble], "Shop::Edge" => %w[grip], "Shop::Rim" => %w[grip])
    assert_equal ["Shop::Chrome"], callers("Shop::Node::Drag", "drag")
    assert_equal ["Shop::Edge"], callers("Shop::Holder::Grip", "HOLD", :singleton)
    assert_equal ["Shop::Rim"], callers("Shop::Front::Grip", "HOLD", :singleton)
  end

  def test_mixins_added_to_classes_outside_the_project
    build(<<~'RUBY')
      module Auditing; private def audit = 1; end
      module Tracing; private def trace = 1; end
      Vendor::Record.include Auditing
      module Vendor::Extra; ::Vendor::Record.extend Tracing; end
      class User < Vendor::Record
        def save = audit
        def self.build = trace
      end
      class Other < Vendor::Different; def save = audit; end
    RUBY
    assert_equal ["User"], callers("Auditing", "audit")
    assert_equal ["User"], callers("Tracing", "trace")
    refute_includes @index.modules, "Vendor::Record"
    assert_equal ["Vendor::Record"], @index.unknown_ancestors(declaration("Auditing", "audit"))
  end

  def test_mixins_added_to_a_class_by_a_single_name
    # A single name inside another module may belong to it, and core classes are known.
    build("module Auditing; private def audit = 1; end\nObject.include Auditing\nmodule Vendor\n  Record.include Auditing\n  ::Plain.include Auditing\nend\nModel.include Auditing\n")
    assert_equal %w[Auditing Model Plain], %w[Auditing Model Object Plain Record Vendor::Record].select { |name| @index.children("Auditing", :instance).include?([name, :instance]) || name == "Auditing" }
  end

  def test_classes_built_by_calls
    source = <<~'RUBY'
      module Shop
        class Failure < StandardError; private def describe = 1; end
        Rejected = Class.new(Failure)
        Line = Struct.new(:price) do
          extend Comparable
          LIMIT = 3
          def total = rounded(price)
          def self.build = allocate_one
          def self.allocate_one = new(LIMIT)
          private_class_method :allocate_one

          private

          def rounded(value) = value
        end
        Point = Data.define(:x) { def shown = hidden; private def hidden = x }
        Helper = Module.new { private def assist = 1 }
        class Line
          include Helper
          def help = assist + RATE
          def Shop.sale = unlock
        end
        class Late < Rejected; def to_s = describe; end
        def Shop.open = unlock
        def self.unlock = 1
        private_class_method :unlock
      end
      Shop::Closed = Class.new(Shop::Rejected) { def to_s = describe }
      Shop::RATE = 2
    RUBY
    build(source)
    names = %w[Shop::Failure Shop::Rejected Shop::Line Shop::Point Shop::Helper Shop::Late Shop::Closed]
    compare_with_ruby(source, names, "Shop::Line" => %w[rounded assist], "Shop::Point" => %w[hidden],
                                     "Shop::Late" => %w[describe], "Shop::Closed" => %w[describe])
    assert_equal ["Shop::Line"], callers("Shop::Line", "allocate_one", :singleton)
    assert_equal %w[Shop Shop], callers("Shop", "unlock", :singleton)
    assert_equal %i[public public], %w[open sale].map { |name| declaration("Shop", name, :singleton).visibility }
    %w[LIMIT RATE].each { |name| assert_equal ["Shop::Line"], callers("Shop", name, :singleton), name }
  end

  def test_user_model
    files = [
      "class ApplicationRecord; def save; run_validations && persist; end; private; def run_validations; true; end; def persist; true; end; end",
      "class User < ApplicationRecord; include Authentication; include Billing; def initialize(email, pwd); @email = email; @password_digest = pwd; end; def login(password); authenticate(password) && touch_login; end; private; def touch_login; @last_login = Time.now; persist; end; end",
      "module User::Authentication; def authenticate(p); digest(p) == @password_digest; end; private; def digest(value); Digest::SHA256.hexdigest(normalize(value)); end; def normalize(value); value.to_s.strip; end; end",
      "module User::Billing; def invoice_email; normalize(@email).downcase; end; end"
    ]
    build(*files)
    runtime = ["class User < ApplicationRecord; end", files[2], files[3], files[1]]
    compare_with_ruby(([files.first] + runtime).join("\n"),
                      %w[ApplicationRecord User User::Authentication User::Billing],
                      "User" => %w[authenticate touch_login persist])
    assert_includes callers("User::Authentication", "normalize"), "User::Billing"
    assert_equal ["User::Billing"], callers("User", "@email")
    assert_equal ["User::Authentication"], callers("User", "@password_digest")
  end

  def test_constants_of_prepended_and_extending_modules
    build("module M; X = 1; Y = 1; end",
          "class A; prepend M; X = 2; end",
          "class B; extend M; class << self; def y = Y; end; end",
          "class C; def x = A::X; end")
    assert_equal ["C"], callers("A", "X", :singleton)
    assert_equal ["B"], callers("M", "Y", :singleton)
    assert_empty callers("M", "X", :singleton)
  end

  def test_a_mixin_that_an_ancestor_has_too
    source = <<~RUBY
      module P; private def pick = 1; end
      module Q; prepend P; end
      class A; include P; end
      class B < A; prepend P; private def pick = 2; def go = pick; end
      class C < A; include Q; end
      class D; prepend P; end
      class E < D; include Q; end
    RUBY
    build(source)
    compare_with_ruby(source, %w[P Q A B C D E], "B" => [])
    assert_equal ["B"], callers("P", "pick")
  end

  def test_a_prepended_module_shares_variables_with_the_class
    build("module M; def b = @x ||= 1; end", "class C; prepend M; def a = @x ||= 2; end", "class D < C; def d = @x; end")
    assert_equal %w[C D], callers("M", "@x").uniq.sort
  end

  def test_mixins_in_included_blocks
    concern = <<~RUBY
      module Concern
        def append_features(base)
          super
          base.class_eval(&@included) if @included
        end
        def included(base = nil, &block) = block ? @included = block : super
      end
    RUBY
    source = <<~RUBY
      module Level
        private def level = 1
      end
      module Silence
        extend Concern
        included do
          include Level
        end
      end
      class Logger
        include Silence
        def call = level
      end
    RUBY
    build(source.sub("extend Concern", "extend ActiveSupport::Concern"))
    compare_with_ruby(concern + source, %w[Level Silence Logger], "Logger" => %w[level])
  end

  def test_modules_that_mix_themselves_in
    source = <<~'RUBY'
      module Tone
        def self.included(base)
          base.extend self
        end
        private def tone = 1
      end
      class Horn
        include Tone
        def self.build = tone
        def call = tone
      end
      module Mute
        private def mute = 1
        Horn.prepend(self)
        Horn.singleton_class.include(self)
      end
      class Horn
        def quiet = mute
        def self.quiet = mute
      end
    RUBY
    build(source)
    compare_with_ruby(source, %w[Tone Mute Horn], "Horn" => %w[tone mute])
    assert_includes callers("Tone", "tone"), "Horn"
    assert_equal [%w[Horn singleton], %w[Mute instance], %w[Tone instance]],
                 @index.chain("Horn", :singleton).first(3).map { |name, level| [name, level.to_s] }
  end

  def test_mixins_that_hooks_add
    source = <<~'RUBY'
      module Level; private def level = 1; end
      module Color; private def color = 1; end
      module Shape; private def shape = 1; end
      module Size; private def size = 1; end
      module Included
        def self.included(base)
          super
          base.send :include, Level
          base.extend Color
        end
      end
      module Extended
        private
        def self.extended(target) = target.include(Shape)
      end
      module Prepended
        def self.prepended(base)
          base.class_eval do
            include Size
          end
        end
      end
      class Lamp
        include Included
        extend Extended
        prepend Prepended
        def call = [level, shape, size]
        def self.build = color
      end
      class Meta
        class << self
          prepend Color
          def color = 2
          def paint = color
        end
      end
    RUBY
    build(source)
    compare_with_ruby(source, %w[Level Color Shape Size Included Extended Prepended Lamp],
                      "Lamp" => %w[level shape size])
    assert_equal %w[Lamp Meta], callers("Color", "color")
  end

  def test_methods_that_a_prepended_hook_defines
    source = <<~'RUBY'
      module Limited
        def self.prepended(base)
          base.class_eval do
            private def exempt = 1
            def run = [quota, exempt]
          end
        end
        def execute = exempt
      end
      class Update
        prepend Limited
        private
        def exempt = 2
        def quota = 3
      end
    RUBY
    build(source)
    compare_with_ruby(source, %w[Limited Update], {})
    assert_equal %w[Limited Limited], callers("Update", "exempt")
    assert_equal %w[Limited], callers("Update", "quota")
  end

  def test_generated_inheritance
    random = Random.new(31_705)
    names = []
    methods = {}
    files = Array.new(200) do |i|
      left, right, base, child = %w[Left Right Base Child].map { |s| "#{s}#{i}" }
      names.concat([left, right, base, child])
      methods[child] = %w[foo bar]
      mixins = [left, right].shuffle(random: random).map do |m|
        "#{%w[include prepend].sample(random: random)} #{m}"
      end
      <<~RUBY
        module #{left}
          private def foo = 1
        end
        module #{right}
          #{random.rand(2).zero? ? "private" : "public"}
          def foo = 2
          def bar = 3
        end
        class #{base}
          private def bar = 4
        end
        class #{child} < #{base}
          #{mixins.join("\n  ")}
          #{random.rand(2).zero? ? "private def foo = 5" : ""}
          def call = [foo, self.bar]
        end
      RUBY
    end
    build(*files)
    compare_with_ruby(files.join("\n"), names, methods)
  end

  # Every constant and method returns its owner, so running the code tells what each name means.
  def random_program(random, id)
    verbs = Hash.new { |all, mod| all[mod] = %w[include prepend].sample(random:) }
    Array.new(2 + random.rand(6)).each_with_index.with_object([]) do |(_, i), made|
      kind = %w[module class].sample(random:)
      outer = made.sample(random:) if random.rand(3).zero?
      name = [outer && outer[:name], "M#{id}x#{i}"].compact.join("::")
      parent = made.select { |mod| mod[:kind] == "class" }.sample(random:) if kind == "class" && random.rand(2).zero?
      body = made.select { |mod| mod[:kind] == "module" && mod != outer }.sample(3, random:).map do |mod|
        "#{random.rand(4).zero? ? "extend" : verbs[mod]} ::#{mod[:name]}"
      end
      %w[KA KB].each { |constant| body << "#{constant} = '#{name}'" if random.rand(3).zero? }
      %w[foo self.foo].each { |method| body << "def #{method} = '#{name}'" if random.rand(4).zero? }
      %w[KA KB foo].each { |read| body << "def #{read}_#{id}x#{i} = #{read}" << "def self.#{read}_#{id}x#{i} = #{read}" }
      text = "#{kind} #{name[/\w+\z/]}#{" < ::#{parent[:name]}" if parent}\n#{body.join("\n")}\nend\n"
      text = "#{outer[:open]}#{text}#{"end\n" * outer[:open].lines.size}" if outer
      made << { name:, kind:, text:, open: "#{outer && outer[:open]}#{kind} #{name[/\w+\z/]}\n" }
    end
  end

  def test_random_programs_against_ruby
    random = Random.new(28_122)
    programs = Array.new(300) { |id| random_program(random, id) }
    build(*programs.map { |mods| mods.map { |mod| mod[:text] }.join })
    names = programs.flatten.map { |mod| mod[:name] }
    output, status = Open3.capture2(RbConfig.ruby, "-rjson", "-e", <<~'RUBY', stdin_data: JSON.generate([programs.flatten.map { |mod| mod[:text] }.join, names]))
      source, names = JSON.parse($stdin.read)
      eval(source, TOPLEVEL_BINDING)
      puts JSON.generate(names.map do |name|
        mod = Object.const_get(name)
        reads = [mod.is_a?(Class) ? mod.new : Object.new.extend(mod), mod].map do |object|
          # Ruby raises where only what is below the module has the name.
          %w[KA KB foo].to_h { |read| [read, object.send("#{read}_#{name[/\d+x\d+\z/]}")] rescue [read, nil] }
        end
        [mod.ancestors.map(&:name) & names, *reads]
      end)
    RUBY
    assert status.success?
    found = @index.declarations.select { |decl| %w[KA KB foo].include?(decl.name) }.each_with_object({}) do |decl, all|
      @index.uses(decl).each { |use| (all[[use.owner, (use.level if decl.kind == :method), decl.name]] ||= Set.new) << decl.owner }
    end
    names.zip(JSON.parse(output)) do |name, (ancestors, *reads)|
      assert_equal ancestors, @index.ancestors(name), name
      %i[instance singleton].zip(reads) do |level, owners|
        owners.compact.each { |read, owner| assert_equal Set[owner], found[[name, (level if read == "foo"), read]], "#{read} in #{name} #{level}" }
      end
    end
  end

  def test_visibility_and_super
    build <<~RUBY
      class A
        private attr_reader :x
        private def foo; end
        def bar; end
        protected :bar
        def self.build; end
        private_class_method :build
        class << self
          private
          def another; end
        end
      end
      class B < A
        def self.run = build
        def foo = super
        def run = self.x
      end
      class B
        def foo2 = foo
      end
    RUBY
    assert_equal :protected, declaration("A", "bar").visibility
    assert_equal :private, declaration("A", "x").visibility
    assert_equal :private, declaration("A", "another", :singleton).visibility
    assert_equal :private, declaration("A", "build", :singleton).visibility
    assert_equal ["B"], callers("A", "build", :singleton)
    assert_equal ["B"], callers("A", "x")
    assert_equal ["B"], callers("A", "foo")
    assert_equal ["B"], callers("B", "foo")
  end

  def test_methods_that_methods_define_are_public
    code = "def top\n  def in_top = 1\nend\nclass A\n  private\n\n  def one\n    def in_one = 1\n  end\n\n  def two = 1\nend\nclass B\n  " \
           "private def three\n    def in_three = 1\n  end\n  class << self\n    private\n\n    def four\n      def in_four = 1\n    end\n  end\nend\n"
    build(code)
    assert_equal({ "top" => :private, "in_top" => :public, "one" => :private, "in_one" => :public, "two" => :private, "three" => :private,
                   "in_three" => :public, "four" => :private, "in_four" => :public },
                 @index.declarations.select { |decl| decl.kind == :method }.to_h { |decl| [decl.name, decl.visibility] })
    of_ruby = "top; A.new.send(:one); B.new.send(:three); B.send(:four); " \
              "p [Object.new.in_top, A.new.in_one, B.new.in_three, B.in_four]"
    assert_equal "[1, 1, 1, 1]\n", Open3.capture2(RbConfig.ruby, "-W0", "-e", code + of_ruby).first
  end

  def test_an_alias_has_the_visibility_of_the_method_by_then
    code = <<~RUBY
      class Aliases
        private
        def a = 1
        alias b a
        alias_method :c, :a
        define_method(:d) { 1 }
        public
        alias e a
        private alias_method(:f, :a)
        def g = 1
        alias h g
        private :g
        alias i g
        private
        alias j h
        define_method("k") { 1 }
        class << self
          private
          define_method(:l) { 1 }
          alias m l
        end
        singleton_class.alias_method :o, :l
      end
    RUBY
    build(code)
    Object.class_eval(code)
    { instance: Aliases, singleton: Aliases.singleton_class }.each do |level, mod|
      %i[private public].each do |visibility|
        names = @index.declarations.select { |d| d.kind == :method && d.level == level && d.visibility == visibility }.map(&:name)
        assert_equal mod.public_send(:"#{visibility}_instance_methods", false).map(&:to_s).sort, names.sort, [level, visibility].inspect
      end
    end
  ensure
    Object.send(:remove_const, :Aliases)
  end

  def test_possible_and_certain
    build <<~RUBY
      class A
        private
        def foo; end
        def bar; end
        def zap; end
      end
      class B < A
        before_action :foo, if: :foo
        validates :foo, unless: :foo
        delegate :baz, to: :foo
        register :foo
        alias_method :also, :foo
        alias other foo
        def use
          send(:foo)
          method(:foo)
          instance_eval { bar }
          obj.send(:bar)
        end
      end
    RUBY
    assert_equal ["B"] * 9, callers("A", "foo")
    assert_empty callers("A", "bar")
    assert @index.uncertain?(declaration("A", "foo"))
    assert @index.uncertain?(declaration("A", "bar"))
    refute @index.uncertain?(declaration("A", "zap"))
  end

  def test_variable_resolution
    build <<~RUBY
      module Vars
        def write; @item = 1; end
        def initialize; @item = 2; end
      end
      class A
        include Vars
        @@x = 1
        @item = 9
        def reset; @item = 3; end
        def use; instance_variable_get(:@item); end
      end
      class B < A
        def self.read = [@item, @@x]
      end
    RUBY
    assert_equal 3, declaration("Vars", "@item").line
    assert_equal %w[Vars A A], callers("Vars", "@item")
    assert_equal ["B"], callers("A", "@item", :singleton)
    assert_equal ["B"], callers("A", "@@x", :singleton)
  end

  def test_constants_and_concerns
    build <<~RUBY
      module Foo
        TOKEN = "test"
        private_constant :TOKEN
        module Auth
          extend ActiveSupport::Concern
          included do
            before_action :check
            configure
            def token = TOKEN
          end
          class_methods do
            private def configure; end
          end
        end
      end
      class A
        include Foo::Auth
        private def check; end
        def self.call = configure
      end
      class B
        def value = Foo::TOKEN
      end
    RUBY
    assert_equal :private, declaration("Foo", "TOKEN", :singleton).visibility
    assert_equal %w[Foo::Auth B], callers("Foo", "TOKEN", :singleton)
    assert_equal ["Foo::Auth"], callers("A", "check")
    assert_equal %w[Foo::Auth A], callers("Foo::Auth::ClassMethods", "configure")
  end

  def test_constants_in_multiple_assignments
    build <<~RUBY
      module M
        module N; end
        A, N::B = 1, 2
      end
    RUBY
    assert_equal 3, declaration("M", "A", :singleton).line
    assert_equal 3, declaration("N", "B", :singleton).line
  end

  def test_rename_guards
    build <<~RUBY, possible_names: ["template_name"]
      module M
        private def call; end
      end
      class B < External
        include M
      end
      class A
        private def foo; end
        private def spare; end
        def taken = foo
      end
      class D
        private def call; end
        def run(name); send(name); end
      end
    RUBY
    refute @index.renamable?(declaration("M", "call"), "new_call")
    assert @index.uncertain?(declaration("D", "call"))
    refute @index.uncertain?(declaration("M", "call"))
    assert @index.renamable?(declaration("A", "foo"), "new_foo")
    refute @index.renamable?(declaration("A", "spare"), "new_spare")
    refute @index.renamable?(declaration("A", "foo"), "taken")
    refute @index.renamable?(declaration("A", "foo"), "template_name")
  end
  def test_visibility_across_files_and_rename_capture
    build "class A; private :foo; end", <<~RUBY
      class A
        def foo = 42
        def run
          prefix_foo = 1
          prefix_foo + foo
        end
        def other = unknown_call
      end
    RUBY
    foo = declaration("A", "foo")
    assert_equal :private, foo.visibility
    refute @index.renamable?(declaration("A", "run"), "prefix_foo")
    refute @index.renamable?(declaration("A", "run"), "unknown_call")
  end

  def test_what_allows_a_rename_and_what_does_not
    code = "class A\n  %s\n  def go = [foo, @x]\nend\n"
    renamable = lambda do |name, new_name, *files|
      build(*files)
      @index.renamable?(declaration("A", name), new_name)
    end
    foo = format(code, "private def foo = 1")
    assert renamable.call("foo", "new_foo", foo)
    refute renamable.call("foo", "fresh", foo, "class B\n  def go\n    fresh = 1\n  end\nend\n")
    # Defined twice, in one file or two, or reached through super or from a mixin along with others.
    refute renamable.call("foo", "new_foo", format(code, "private def foo = 1\n  private def foo = 2"))
    refute renamable.call("foo", "new_foo", foo, "class A\n  private def foo = 2\nend\n")
    refute renamable.call("foo", "new_foo", format(code, "private def foo = super"))
    mixin = "module M\n  def run = foo\nend\nclass B\n  include M\n  private def foo = 2\nend\n"
    assert renamable.call("foo", "new_foo", foo, mixin)
    refute renamable.call("foo", "new_foo", "class A; include M; end\n#{foo}", mixin)
    # Only its visibility stands twice, or a variable is assigned twice.
    assert renamable.call("foo", "new_foo", format(code, "def foo = 1"), "class A\n  private :foo\nend\n")
    assert renamable.call("@x", "@new_x", format(code, "def initialize = @x = 1\n  def set = @x = 2"))
  end

  def test_an_updated_copy_leaves_the_index_as_it_was
    mixin, use = "module Mixin\n  def go = @seen\nend\n", "class Other\n  def initialize = @seen = 1\nend\n"
    first = build(mixin, use)
    other = build(mixin.sub("@seen", "1"), use)
    copy = first.dup
    copy.update(%w[0.rb 1.rb].map { |path| other.file(path) }, { "view.erb" => [] })
    assert_equal [Set["@seen"], Set[]], [first.strays, copy.strays]
  end

  def test_what_else_a_rename_minds
    build("module M\n  private def work = 1\n  def go = work\nend\n")
    assert @index.renamable?(declaration("M", "work"), "new_work")
    # A mixin that unknown code takes meets calls that nothing here answers.
    build("module M\n  private def work = 1\n  def go = work\nend\n", "class B; def go = work; end")
    refute @index.renamable?(declaration("M", "work"), "new_work")
    # A class that an expression with a mixin names is not in every object, and a constant is not looked up in one.
    build("class A\n  private def work = 1\n  def go = work\nend\n", "class B\n  include Tools.with(A)\n  def go = work\nend\n")
    assert @index.renamable?(declaration("A", "work"), "new_work")
    build("class A\n  LIMIT = 1\n  private_constant :LIMIT\n  def go = LIMIT\nend\n", "module N; def go = LIMIT; end\n")
    assert_empty @index.suspects(declaration("A", "LIMIT", :singleton)).to_a
    # The call may reach the method of either class.
    build("class A\n  include M\n  private def work = 1\nend\nclass B\n  include M\n  private def work = 2\nend\n", "module M; def go = work; end\n")
    assert_equal "a use in 1.rb may reach another work", @index.rename_obstacle(declaration("A", "work"), "new_work")
    # Classes that the same extension defines may be related.
    pair = "class A\n  private def work = 1\n  def go = work\nend\nclass B\n  private def work = 1\nend\n"
    { %w[A] => true, %w[A B] => false }.each do |names, expected|
      build(pair)
      index = Declscope::Index.new(@index.instance_variable_get(:@files).values, excluded: { "ext/a.c" => names.to_set })
      assert_equal expected, index.renamable?(index.declarations.find { |d| d.name == "work" && d.owner == "A" }, "new_work"), names.inspect
    end
  end

  def test_places_that_may_refer_to_a_declaration
    build("module M\n  private def work = 1\nend\n", <<~CODE, "eval 'x = other + 1'\neval 'x = work + 1'\n")
      class B
        def go = work

        def run = [work, 1,
                   work]
      end
    CODE
    assert_equal ["1.rb:2", "1.rb:4", "1.rb:5", "2.rb:2"], @index.suspects(declaration("M", "work")).to_a
  end

  def test_the_call_that_hides_a_constant
    code = "class A\n  X = 1\n  private_constant :X\nend\n"
    build(code, "class A\n  public_constant :X\nend\n")
    shown = declaration("A", "X", :singleton)
    assert_equal [:public, nil, nil], [shown.visibility, shown.hider, @index.hiding(shown)]
    build(code)
    hidden = declaration("A", "X", :singleton)
    assert_equal ["0.rb", 3], [hidden.hider, @index.hiding(hidden).start_line]
  end

  def test_where_a_variable_is_declared
    build("class A\n  def set = @x = 0\nend\n", "class A\n  def initialize = @x = 1\nend\n", "class A\n  def initialize = @x = 2\nend\n")
    assert_equal "1.rb", declaration("A", "@x").file.path
  end

  def test_uses_come_in_the_order_of_the_text
    build("class A\n  private def work = 1\n  def go = [self.work, work, self.work, work]\nend\n")
    uses = @index.uses(declaration("A", "work"))
    assert_equal uses.map { |use| use.location.start_offset }.sort, uses.map { |use| use.location.start_offset }
    build("class A; end\n", "class B\n  def go(a) = [a.work, a.work, a.rest]\nend\n")
    assert_equal [2, 1, 0], %w[work rest none].map { |name| @index.calls_on_objects(name) }
  end

  def test_facts_can_be_kept_elsewhere
    build("module A; class B::C; end; end")
    facts = Declscope::Index::Facts.collect(@index.file("0.rb"), ->(_, raw) { "X::#{raw}" })
    assert_equal "X::B::C", Marshal.load(Marshal.dump(facts)).modules.last.first
  end

  def test_nested_lookup_and_cycle
    build <<~RUBY
      module N
        module M
          private def run; end
        end
        class A
          include M
          def foo = run
        end
      end
      class Circular < Circular; end
      module Count
        private def count = 1
        private def count=(n); end
      end
      class C
        include Count
        def add; self.count += 1; end
      end
    RUBY
    assert_equal ["N::A"], callers("N::M", "run")
    assert_equal ["Circular"], @index.ancestors("Circular")
    assert_equal ["C"], callers("Count", "count")
    assert_equal ["C"], callers("Count", "count=")
    refute @index.renamable?(declaration("Count", "count"), "prefix_count")
  end

  def test_a_module_opened_by_its_name
    build <<~RUBY, <<~OTHER
      class A
        def self.make = 1
        private_class_method :make
        private def work = 1
      end
      module Loud
        def make = super
      end
      module Deep
        A.class_eval { def nested = work }
      end
    RUBY
      A.class_eval do
        def go = work
        private

        def own = 2
      end
      class << A
        def build = make
      end
      A.singleton_class.prepend(Loud)
      def later = A.class_eval { def hidden = work }
    OTHER
    assert_equal ["A"], callers("A", "work")
    assert_equal ["Loud"], callers("A", "make", :singleton)
    assert_equal ["A"], callers("Loud", "make")
    assert_equal :private, declaration("A", "own").visibility
    assert_equal [["Loud", :instance], ["A", :singleton]], @index.chain("A", :singleton).first(2)
    refute(@index.declarations.any? { |decl| %w[nested hidden].include?(decl.name) })
  end

  def test_visibility_of_names_in_an_array
    calls = ["private :a, :b", "private [:a, 'b']", "private %i[a b]", "private(*%i[a b])", "private(*names)"]
    results = calls.map do |call|
      build "class A\n  def a = 1\n  def b = 1\n  #{call}\nend"
      %w[a b].map { |name| declaration("A", name).visibility }
    end
    assert_equal [%i[private private]] * 4 << %i[public public], results
    build "class A\n  private(*attr_accessor(:a))\n  def self.b = 1\n  private_class_method %i[b]\nend"
    found = [declaration("A", "a"), declaration("A", "a="), declaration("A", "b", :singleton)]
    assert_equal %i[private private private], found.map(&:visibility)
  end

  def test_private_class_method_below_module_function
    build <<~RUBY
      module A
        module_function
        def run = helper
        def helper = 1
        private_class_method :helper
        def self.build = 1
        private_class_method :build
      end
      module B
        def run = 1
        def self.run = 2
        private_class_method :run
      end
    RUBY
    visibility = @index.declarations.select { |decl| decl.kind == :method }.to_h { |decl| [[decl.owner, decl.level, decl.name], decl.visibility] }
    assert_equal({ ["A", :instance, "run"] => :public, ["A", :instance, "helper"] => :private, ["A", :singleton, "build"] => :private,
                   ["B", :instance, "run"] => :public, ["B", :singleton, "run"] => :private }, visibility)
  end

  def test_top_level_method_and_blocks
    build <<~RUBY
      def util; end
      module A
        module_function
        def call; util; end
        def self.log; end
        def self.check; self.log; end
        define_method(:run) { util }
        Class.new do
          def missing; end
          util
        end
      end
    RUBY
    assert_equal %w[A A], callers("Object", "util")
    assert @index.uncertain?(declaration("Object", "util"))
    assert_equal :public, declaration("A", "call").visibility
    assert_equal ["A"], callers("A", "log", :singleton)
    refute @index.declarations.any? { |d| d.name == "missing" }
  end

  def test_constants_of_a_superclass_are_looked_up_around_the_class
    build <<~RUBY
      class A
        class Part; end
        private_constant :Part
      end
      class B < A
        class Piece < Part
          class Part; end
        end
      end
    RUBY
    assert_equal ["B::Piece"], callers("A", "Part", :singleton)
  end

  def test_blocks_and_lambdas_that_run_on_an_instance
    build <<~RUBY
      module Kernel
        private def quietly = yield
      end
      class A
        private def check = 1
        def self.build = 1
        private_class_method :build
      end
      class B < A
        before_save { [1].each { check } }
        validates :name, if: -> { check }
        rescue_from(Oops) { |e| check }
        test("name") { quietly { check } }
        def self.make = after_save { check }
        def go = before_save { check }
        before_save { build }
        scope(:recent) { check }
        %w[a b].each { |name| test(name) { check } }
        [1].map { build }
        retry_on(Oops) { check }
      end
    RUBY
    assert_equal ["B"] * 7, callers("A", "check")
    assert_equal ["B"] * 2, callers("A", "build", :singleton)
    assert_equal ["B"], callers("Kernel", "quietly")
    assert @index.uncertain?(declaration("A", "check"))
    refute @index.uncertain?(declaration("A", "build", :singleton))
  end

  def test_pack_generated_methods
    build(<<~RUBY)
      class Profile; def name = 1; end
      class User
        delegate :name, :email, to: :profile, private: true
        delegate :title, to: :profile, prefix: true
        delegate :size, to: :profile, prefix: :pro
      end
    RUBY
    assert_equal :private, declaration("User", "email").visibility
    assert_equal :public, declaration("User", "profile_title").visibility
    declaration("User", "pro_size")
  end

  def test_other_ways_to_open_a_module
    build(<<~RUBY)
      module Shop
        class Cart
          class << Cart
            private def total = 1
          end
          class << Shop
            def open = close
            private def close = 1
          end
        end
        Item = _ = Struct.new(:name) do
          private def label = name
        end
      end
    RUBY
    assert_equal :private, declaration("Shop::Cart", "total", :singleton).visibility
    assert_equal ["Shop"], callers("Shop", "close", :singleton)
    assert_equal :private, declaration("Shop::Item", "label").visibility
  end

  def test_visibility_of_methods_that_a_call_defines
    build(<<~RUBY)
      class User
        private delegate :name, to: :profile
        private(*delegate(:email, :title, to: :profile))
        private memoize def age = 1
        private
        delegate :size, to: :profile
      end
    RUBY
    visibility = %w[name email title age size].to_h { |name| [name, declaration("User", name).visibility] }
    assert_equal({ "name" => :private, "email" => :private, "title" => :private, "age" => :private, "size" => :public }, visibility)
  end
end

class ResolverTest < Minitest::Test
  NAMES = %w[A B C D E F G].freeze
  KEYS = [*NAMES, "Object"].product(%i[instance singleton]).freeze
  Site = Struct.new(:owner, :level, :name, :kind, :via, :parents)

  # A class, a module or nothing, with what it takes. Few of the relations end in a cycle.
  def pick(rng, name)
    return if rng.rand(4).zero?

    kind = rng.rand(3).zero? ? :module : :class
    others = rng.rand(12).zero? ? NAMES : NAMES.select { |other| other < name }
    ways = %i[include prepend extend].select { rng.rand(4).zero? }
    ways << :superclass if kind == :class && rng.rand(3).positive?
    [kind, ways.map { |way| [name, way, others.sample(random: rng), [name]] }.select { |edge| edge[2] }]
  end

  def shape(parts, object)
    [parts.compact.transform_values(&:first), [*parts.compact.values.flat_map(&:last), *object]]
  end

  # What code finds, by the plain rules: a variable belongs to the farthest module, unless one is
  # prepended to it, and a method to the nearest.
  def plain(resolver, definitions, site)
    has = ->(key) { definitions.key?(key) }
    look = lambda do |key|
      chain = resolver.chain(key)
      next (chain.index([site.owner, site.level])&.then { |at| chain.drop(at + 1).find(&has) }) if site.via == :super
      next chain.find(&has) if site.kind == :method

      found = chain.reverse_each.find(&has) or next
      own = resolver.chain(found)
      own.first(own.index(found)).reverse_each.find(&has) || found
    end
    key = [site.owner, site.level]
    from = site.via == :included ? resolver.children([site.owner, :instance]).map { |name, _| [name, :singleton] } : resolver.children(key)
    found = ([look.(key)] if site.via != :included && look.(key)) || from.filter_map(&look).uniq
    found = [[site.owner, :singleton], *resolver.children([site.owner, :singleton])].filter_map(&look).uniq if found.empty? && site.via == :block
    found = [["Object", :instance]].select(&has) if found.empty? && site.kind == :method && site.via != :super
    found.to_set { |holder| definitions[holder]["m"] }
  end

  def test_what_code_finds
    (1..150).each do |seed|
      rng = Random.new(seed)
      share = rng.rand(1..6)
      definitions = KEYS.select { rng.rand(6) < share }.shuffle(random: rng).to_h { |key| [key, { "m" => key.join(" ") }] }
      modules, edges = shape(NAMES.to_h { |name| [name, pick(rng, name)] }, nil)
      definitions.select! { |(owner, _), _| owner == "Object" || modules.key?(owner) }
      resolver = Declscope::Resolver.new(modules, edges, definitions, { "m" => definitions.keys }.reject { |_, keys| keys.empty? })
      modules.keys.product(%i[instance singleton], %i[method ivar], %i[call super included block]).each do |owner, level, kind, via|
        next if kind == :ivar && via != :call

        site = Site.new(owner, level, "m", kind, via, [])
        assert_equal plain(resolver, definitions, site), resolver.resolve(site).to_set, "seed #{seed} #{site.to_a}"
      end
      modules.keys.permutation(2) do |owner, holder|
        above = %i[instance singleton].any? { |level| resolver.chain([owner, level]).any? { |name, _| name == holder } }
        assert_equal above, resolver.relation(owner, holder) == :descendant, "seed #{seed} #{owner} #{holder}" if above || modules[owner] == :class
      end
    end
  end

  # What a constant path in an edge means: the modules, the edges, a key and its chain.
  PATHS = {
    "a class around the code before what it inherits" => [%w[Kid Base Kid::M Base::M], [["Kid", :superclass, "Base", []], ["Kid::In", :include, "M", ["Kid"]]], "Kid::In", %w[Kid::In Kid::M]],
    "what the class around the code inherits" => [%w[Kid Base Base::M M], [["Kid", :superclass, "Base", []], ["Kid::In", :include, "M", ["Kid"]]], "Kid::In", %w[Kid::In Base::M]],
    "an outer class around the code before what the inner one inherits" => [%w[Kid Base Out Out::M Base::M], [["Kid", :superclass, "Base", []], ["Kid::In", :include, "M", %w[Kid Out]]], "Kid::In", %w[Kid::In Out::M]],
    "a superclass of the same name" => [%w[Kid Base Base::M M], [["Kid", :superclass, "Base", []], ["Base::M", :superclass, "M", ["Kid"]]], "Base::M", %w[Base::M M]],
    "a superclass of the same name in an ancestor" => [%w[Kid Base Base::M Kid::M], [["Kid", :superclass, "Base", []], ["Kid::M", :superclass, "M", ["Kid"]]], "Kid::M", %w[Kid::M Base::M]]
  }.freeze

  def test_what_a_constant_path_means
    PATHS.each do |name, (modules, edges, owner, chain)|
      resolver = Declscope::Resolver.new([*modules, owner].to_h { |mod| [mod, :class] }, edges, {}, {})
      assert_equal chain, resolver.chain([owner, :instance]).map(&:first), name
    end
  end

  def test_what_is_unknown
    [["A", :include, "Gone", nil], ["A", :include, "Gone", ["A"]]].zip([[], ["Gone"]]) do |edge, unknown|
      assert_equal unknown, Declscope::Resolver.new({ "A" => :class }, [edge], {}, {}).unknown(Site.new("A", :instance, "m", :method))
    end
  end

  def test_constants
    edges = [["Kid", :superclass, "Base", []], ["Kid", :extend, "Ext", []]]
    names = %w[Kid Base Out Ext Out::Pre Base::Pre]
    definitions = { ["Out::Pre", :constant] => { "X" => :out }, ["Base::Pre", :constant] => { "X" => :base }, ["Ext", :constant] => { "E" => :ext }, ["", :constant] => { "T" => :top } }
    holders = { "X" => [["Out::Pre", :constant], ["Base::Pre", :constant]], "E" => [["Ext", :constant]], "T" => [["", :constant]] }
    resolver = Declscope::Resolver.new(names.to_h { |name| [name, :class] }, edges, definitions, holders)
    { ["Pre::X", %w[Kid Out], :instance] => [:out], ["Pre::X", %w[Kid], :instance] => [:base], ["Out::T", %w[Kid], :instance] => [], ["T", %w[Kid], :instance] => [:top],
      ["E", %w[Kid], :singleton] => [:ext], ["E", %w[Kid], :instance] => [], ["E", [], :singleton] => [] }.each do |(name, parents, level), found|
      assert_equal found, resolver.resolve(Site.new(parents.first, level, name, :constant, :call, parents)), "#{name} in #{parents} #{level}"
    end
  end

  # What a resolver says about every pair of modules and every way to call.
  def answers(resolver, modules)
    names = [*modules.keys, "Object"]
    keys = names.product(%i[instance singleton])
    { chains: keys.to_h { |key| [key, resolver.chain(key)] },
      children: keys.to_h { |key| [key, resolver.children(key).sort] },
      relations: names.product(names).to_h { |pair| [pair, resolver.relation(*pair)] },
      found: keys.product([:call, :super, :included, :block]).to_h { |key, via| [[key, via], resolver.resolve(Site.new(*key, "m", :method, via, [])).to_set] },
      related: keys.to_h { |key| [key, resolver.related(Site.new(*key, "m", :method)).to_set] } }
  end

  def test_a_module_without_a_chain_yet
    resolver = Declscope::Resolver.new({ "A" => :module }, [], {}, {})
    assert_empty resolver.restructure({ "A" => :module }, [["Object", :include, "A", []]])
  end

  def test_a_changed_resolver_equals_a_new_one
    (1..150).each do |seed|
      rng = Random.new(seed)
      definitions = KEYS.select { rng.rand(2).zero? }.to_h { |key| [key, { "m" => key.join(" ") }] }
      parts = NAMES.to_h { |name| [name, pick(rng, name)] }
      modules, edges = shape(parts, nil)
      resolver = Declscope::Resolver.new(modules, edges, definitions, { "m" => definitions.keys })
      before = answers(resolver, modules)
      6.times do |step|
        NAMES.sample(rng.rand(1..2), random: rng).each { |name| parts[name] = pick(rng, name) }
        old, chains, kept = modules, before[:chains], resolver
        modules, edges = shape(parts, ([["Object", :include, NAMES.sample(random: rng), []]] if rng.rand(3).zero?))
        resolver = kept.copy(definitions, { "m" => definitions.keys }) if rng.rand(3).zero?
        changes = resolver.restructure(modules, edges)
        full = answers(Declscope::Resolver.new(modules, edges, definitions, { "m" => definitions.keys }), modules)
        assert_equal before, answers(kept, old), "seed #{seed} step #{step}: a copy changed" unless kept.equal?(resolver)
        before = answers(resolver, modules)
        full.each { |part, expected| assert_equal expected, before[part], "seed #{seed} step #{step} #{part}" }
        # Every module with another chain or kind is told, along with those it reached or reaches.
        told = changes.group_by(&:first)
        (chains.keys | full[:chains].keys).each do |key|
          was, now = chains[key], full[:chains][key]
          next if was == now && old[key.first] == modules[key.first]

          assert told.key?(key.first), "seed #{seed} step #{step} #{key}"
          next unless told[key.first].any? { |_, _, front| front.nil? }

          assert_empty [*was, *now].map(&:first) - told[key.first].flat_map { |_, reached| reached }, "seed #{seed} step #{step} #{key}"
        end
      end
    end
  end
end
