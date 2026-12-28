# frozen_string_literal: true

require "minitest/autorun"
require "declscope"
require "declscope/fix"

class FixTest < Minitest::Test
  FileOf = Struct.new(:path, :content)

  def edit(file, start, finish, text) = Declscope::Edit.new(file, start, finish, text)

  def test_a_statement_that_a_backslash_continues
    { "\\\nclass A" => 2, "x = \\\r\n1" => 7, "# \\\nclass A" => 4, "x\nclass A" => 2, "class A" => 0 }.each do |content, offset|
      assert_equal content.start_with?("\\", "x ="), Declscope::Fix.continued?(content, offset), content
    end
  end

  def test_edits_that_touch_or_overlap
    file = FileOf.new("a.rb", "abcdef")
    assert_equal({ file => "ABCdEf" }, Declscope::Fix.merge([edit(file, 0, 2, "AB"), edit(file, 2, 3, "C"), edit(file, 4, 5, "E")]))
    error = assert_raises(Declscope::Error) { Declscope::Fix.merge([edit(file, 0, 3, "x"), edit(file, 2, 4, "y")]) }
    assert_equal "overlapping edits in a.rb", error.message
  end

  def test_a_directive_goes_with_its_line
    { "# declscope:x\r\n1" => "1", "  # declscope:x\n1" => "1", "1 # declscope:x\r\n2" => "1\r\n2", "# declscope:x" => "" }.each do |text, left|
      file = FileOf.new("a.rb", text)
      location = Declscope::Location.from(Prism.parse_comments(text).first.location)
      edits = Declscope::Fix.remove(file, Declscope::Directive.new("x", "", [], location, nil))
      assert_equal({ file => left }, Declscope::Fix.merge(edits), text)
    end
  end

  def test_diffs
    lines = Array.new(12) { |i| "#{i + 1}\n" }
    file = FileOf.new("my file.rb", lines.join)
    edits = [edit(file, 0, 0, "new\n"), edit(file, lines.first(10).sum(&:size), lines.first(11).sum(&:size), "")]
    assert_equal <<~DIFF, Declscope::Fix.diff(file, edits)
      --- a/my file.rb\t
      +++ b/my file.rb\t
      @@ -1,4 +1,5 @@
      +new
       1
       2
       3
       4
      @@ -8,5 +9,4 @@
       8
       9
       10
      -11
       12
    DIFF
    file = FileOf.new("a.rb", "# only")
    assert_equal "--- a/a.rb\n+++ b/a.rb\n@@ -1,1 +0,0 @@\n-# only\n\\ No newline at end of file\n", Declscope::Fix.diff(file, [edit(file, 0, 6, "")])
  end
end
