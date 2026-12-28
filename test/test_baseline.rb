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
      wide = ["lib", "overpublic", "foo", "A#g"]
      baseline.write({ path => [key, wide] }, ["lib"], merge: false)
      baseline.write({ path => [] }, ["lib"], merge: true, shrink: false)
      assert_equal [wide], baseline.load(path)
      baseline.write({ path => [] }, ["lib"], merge: true)
      assert_empty baseline.load(path)
    end
  end

  def test_records_follow_the_file
    Dir.mktmpdir do |dir|
      path = File.join(dir, "base.yml")
      write = lambda do |name, age|
        Declscope::Baseline.write({ path => [["lib", "boundary", "foo", name]] }, ["lib"], merge: false)
        File.utime(Time.now - age, Time.now - age, path)
        Declscope::Baseline.records(path)
      end
      first = write.call("A#f", 100)
      assert_same first, Declscope::Baseline.records(path)
      assert_equal ["A#go"], write.call("A#go", 200).map(&:last)
      # One that has just changed may change again within the precision of its time.
      write.call("A#g", 0)
      time = File.mtime(path)
      File.write(path, File.read(path).sub("A#g", "A#h"))
      File.utime(time, time, path)
      assert_equal ["A#h"], Declscope::Baseline.records(path).map(&:last)
    end
  end

  def test_file_stays_readable_and_a_link
    Dir.mktmpdir do |dir|
      path, link = File.join(dir, "base.yml"), File.join(dir, "link.yml")
      write = ->(to) { Declscope::Baseline.write({ to => [["lib", "boundary", "foo", "A#f"]] }, ["lib"], merge: false) }
      write.call(path)
      assert_equal 0o666 & ~File.umask, File.stat(path).mode & 0o777
      File.chmod(0o640, path)
      File.symlink(path, link)
      write.call(link)
      assert File.symlink?(link)
      assert_equal 0o640, File.stat(path).mode & 0o777
      File.chmod(0o755, path)
      write.call(path)
      assert_equal 0o755, File.stat(path).mode & 0o777
    end
  end
end
