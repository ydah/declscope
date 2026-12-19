require "minitest/autorun"
require "tmpdir"
require_relative "../lib/declscope/baseline"

class BaselineTest < Minitest::Test
  def test_regenerate_and_merge
    Dir.mktmpdir do |dir|
      path = File.join(dir, "base.yml")
      File.write(path, "[corrupt")
      key = ["lib", "boundary", "foo", "A#f"]
      baseline = Declscope::Baseline
      assert_raises(ArgumentError) { baseline.load(path) }
      baseline.write({ path => [key, key] }, ["lib"], merge: false)
      assert_equal [key], baseline.load(path)
      baseline.write({ path => [] }, ["app"], merge: true)
      assert_equal [key], baseline.load(path)
      baseline.write({ path => [] }, ["lib"], merge: true)
      assert_empty baseline.load(path)
    end
  end
end
