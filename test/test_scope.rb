# frozen_string_literal: true

require "minitest/autorun"
require "declscope"

class ScopeTest < Minitest::Test
  include Declscope

  NAMES = %w[billing user ../lib/auth].freeze

  def random_use(rng)
    Access.new(NAMES.sample(random: rng), rng.rand < 0.1, rng.rand < 0.3, rng.rand < 0.4, rng.rand < 0.3)
  end

  def random_scope(rng)
    return Scope::SHARED if rng.rand < 0.1

    pool = Scope::RELATIONS + NAMES
    Scope.new(pool.select { rng.rand < 0.35 })
  end

  def test_parse_and_spelling
    assert_equal Scope::PRIVATE, Scope.parse("private")
    assert_equal Scope::SHARED_TEST, Scope.parse("shared(test)")
    scope = Scope.parse("shared(billing,descendants, test, ../models/user)")
    assert_equal "shared(test, descendants, ../models/user, billing)", scope.to_s
    assert_equal scope, Scope.parse(scope.to_s)
    assert_nil Scope.parse("ignore")
    assert_raises(ArgumentError) { Scope.parse("shared(Billing)") }
    assert_raises(ArgumentError) { Scope.parse("shared(test,)") }
  end

  def test_order_is_a_partial_order_consistent_with_admission
    rng = Random.new(20_261_220)
    scopes = Array.new(300) { random_scope(rng) }
    uses = Array.new(500) { random_use(rng) }
    scopes.each_slice(3) do |a, b, c|
      assert a <= a
      assert_equal a, b if a <= b && b <= a
      assert a <= c if a <= b && b <= c
      next unless a <= b

      uses.each { |use| assert b.admits?(use), "#{b} must admit what #{a} admits" if a.admits?(use) }
    end
  end

  def test_narrowest_admits_everything_and_is_minimal
    rng = Random.new(42)
    300.times do
      uses = Array.new(rng.rand(1..6)) { random_use(rng) }
      scope = Scope.narrowest(uses, max_names: 3)
      assert uses.all? { |use| scope.admits?(use) }, scope.to_s
      next if scope.everyone?

      scope.principals.each do |p|
        narrower = Scope.new(scope.principals.to_a - [p])
        refute uses.all? { |use| narrower.admits?(use) }, "#{scope} keeps a redundant #{p}"
      end
    end
  end

  def test_relations_survive_over_names
    use = Access.new("admin", false, false, true, false)
    assert_equal "shared(descendants)", Scope.narrowest([use]).to_s
    assert_equal Scope::SHARED, Scope.narrowest(%w[a b c d].map { |n| use.with(namespace: n, descendant: false) })
  end
end
