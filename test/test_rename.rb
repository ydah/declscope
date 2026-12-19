require "minitest/autorun"
require "tmpdir"
require "declscope"

class RenameTest < Minitest::Test
  def changes(code, test: "")
    Dir.mktmpdir do |root|
      File.write(File.join(root, ".declscope.yaml"), "rules: {naming: {qualify: always, fix: true}}")
      File.write(File.join(root, "cache.rb"), code)
      File.write(File.join(root, "client_spec.rb"), test)
      analysis = Declscope::Analysis.new(Declscope::Project.new(root:, tests: false))
      analysis.verify
      return Declscope::Fix.changes(analysis.diagnostics).values
    end
  end

  def test_excluded_test_prevents_rename
    assert_empty changes("class Client; private def read = 1; end", test: "Client.new.send(:read)")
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

  def test_do_not_rename_an_implicit_attribute
    assert_empty changes("class Client; attr_reader :value; def initialize; @value = 1; end; end")
  end
end
