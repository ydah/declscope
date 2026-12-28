# frozen_string_literal: true

require "minitest/autorun"
require "minitest/mock"
require "tmpdir"
require "fileutils"
require "declscope"

class GemVariablesTest < Minitest::Test
  # The code of a gem reads a variable that a class of the project sets, and names it only in a macro.
  def with_gem(code)
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p([File.join(dir, "gem/lib"), File.join(dir, "app")])
      File.write(File.join(dir, "gem/lib/vend.rb"), code)
      File.write(File.join(dir, "app/Gemfile.lock"), "GEM\n  specs:\n    vend (1.0)\n")
      File.write(File.join(dir, "app/census.rb"), "class Census\n  include Vend\n  def initialize(setup) = @odd_setup = setup\nend\n")
      spec = Gem::Specification.new { |gem| gem.name, gem.version = "vend", "1.0" }
      spec.full_gem_path = File.join(dir, "gem")
      Gem::Specification.stub(:find_by_name, spec) do
        analysis = Declscope::Analysis.new(Declscope::Project.new(root: File.join(dir, "app")), dead: true)
        site = analysis.sites.find { |other| other.decl.name == "@odd_setup" }
        yield analysis.diagnostics.map(&:message), analysis.rename_caution(site, "@other_setup")
      end
    end
  end

  def test_a_macro_of_a_gem_reads_the_variable
    ["attr_reader :odd_setup", "attr_accessor(:more,\n    :odd_setup)", "attr_reader(*%i[odd_setup more])"].each do |macro|
      with_gem("module Vend\n  #{macro}\nend\n") do |dead, caution|
        assert_empty dead, macro
        assert_match(/Vend \(.*vend.rb:2\) may also define or use/, caution, macro)
      end
    end
  end

  def test_a_method_of_that_name_does_not
    with_gem("module Vend\n  def odd_setup = 1\n  attr_reader :more\nend\n") do |dead, caution|
      assert_equal ['nothing reads private ivar Census#@odd_setup'], dead
      assert_nil caution
    end
    # Naming the module is not defining it, and the place is that of the name.
    with_gem("Vend.odd_setup\nclass Other\n  attr_reader :odd_setup\nend\n") do |_, caution|
      refute_match(/vend\.rb/, caution)
    end
    with_gem("\n\nmodule Vend\n  attr_reader :odd_setup\nend\n") { |_, caution| assert_match(/vend\.rb:4\)/, caution) }
  end
end
