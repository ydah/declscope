# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "declscope"

class ConfigTest < Minitest::Test
  def load(yaml)
    Dir.mktmpdir do |dir|
      File.write(path = File.join(dir, ".declscope.yaml"), yaml)
      Declscope::Config.new.load(path).settings
    end
  end

  def test_the_documented_defaults
    %w[configuration runtime-evidence].each do |name|
      text = File.read(File.expand_path("../docs/#{name}.md", __dir__))
      assert_equal Declscope::Config::DEFAULTS, load(text[/^```yaml\n(.*?)^```/m, 1]), name
    end
  end

  def test_values_of_the_wrong_kind
    { "tests: {roots: [lib]}" => "tests.roots must be a mapping",
      "tests: {roots: {'': [lib]}}" => 'tests.roots: invalid key ""',
      "tests: {roots: {1: [lib]}}" => "tests.roots: invalid key 1",
      "tests: {roots: {spec: lib}}" => "tests.roots.spec must be a list of non-empty strings",
      "rules: {naming: {vocabulary: {cart: ['']}}}" => "rules.naming.vocabulary.cart must be a list of non-empty strings",
      "rules: {scopes: {max_names: -1}}" => "expected a non-negative integer for rules.scopes.max_names",
      "rules: {scopes: {max_names: 1.5}}" => "expected a non-negative integer for rules.scopes.max_names",
      "snapshot: {eager_load: 1}" => "expected true or false for snapshot.eager_load",
      "baseline: ''" => "expected a path for baseline",
      "baseline: 1" => "expected a path for baseline" }.each do |yaml, message|
      error = assert_raises(ArgumentError, yaml) { load(yaml) }
      assert_equal message, error.message.split(": ", 2).last, yaml
    end
    assert_equal 0, load("rules: {scopes: {max_names: 0}}").dig("rules", "scopes", "max_names")
    assert_equal [true, false], load("rules: {naming: {public: true, fix: false}}").dig("rules", "naming").values_at("public", "fix")
  end
end
