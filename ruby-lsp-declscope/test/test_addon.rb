# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "ruby_lsp/internal"
require "ruby_lsp/test_helper"
require "ruby_lsp/declscope/addon"

class AddonTest < Minitest::Test
  include RubyLsp::TestHelper

  BILLING = <<~RUBY
    class User
      def invoice = normalize("x")
    end
  RUBY

  def hover(server, uri, line, character)
    server.process_message(id: 1, method: "textDocument/hover",
                           params: { textDocument: { uri: }, position: { line:, character: } })
    pop_result(server).response&.contents&.value.to_s
  end

  def test_a_long_analysis_does_not_hold_up_the_editor
    addon = RubyLsp::Declscope::Addon.new
    ready = Queue.new
    workspace = Object.new
    workspace.define_singleton_method(:query) { |**| ready.pop }
    addon.instance_variable_set(:@workspace, workspace)
    addon.instance_variable_set(:@lock, Mutex.new)
    assert_nil addon.query
    ready << :first
    sleep 0.01 until (found = addon.query)
    assert_equal :first, found
    addon.workspace_did_change_watched_files([])
    ready << :second
    assert_equal :second, addon.query
    assert_equal :second, addon.query
  end

  def test_hover_while_other_files_are_broken
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      File.write(File.join(root, "Gemfile"), "")
      File.write(File.join(root, "user.rb"), "class User\n  private def normalize(value) = value\nend\n")
      File.write(File.join(root, "billing.rb"), BILLING)
      File.write(File.join(root, "draft.rb"), "class Draft\n")
      Dir.chdir(root) do
        uri = URI("file://#{root}/billing.rb")
        with_server(BILLING, uri) { |server, _| assert_includes hover(server, uri, 1, 18), "User#normalize" }
        File.write(File.join(root, ".declscope.yaml"), "rules: [")
        with_server(BILLING, uri) do |server, _|
          _, err = capture_io { assert_empty hover(server, uri, 1, 18) }
          assert_includes err, "declscope: "
        end
      end
    end
  end

  def test_hover_explains_a_use_across_files
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      File.write(File.join(root, "Gemfile"), "")
      File.write(File.join(root, "user.rb"), "class User\n  private def normalize(value) = value\nend\n")
      File.write(File.join(root, "billing.rb"), BILLING)
      Dir.chdir(root) do
        uri = URI("file://#{root}/billing.rb")
        with_server(BILLING, uri) do |server, _|
          text = hover(server, uri, 1, 18)
          assert_includes text, "User#normalize"
          assert_includes text, "evidence: static"

          assert_includes text, "private does not admit"

          server.global_state.index.index_all(uris: [])
          File.write(File.join(root, "user.rb"), "class User\n  def normalize(value) = value\nend\n")
          assert_includes hover(server, uri, 1, 18), "private does not admit"
          server.process_message(method: "workspace/didChangeWatchedFiles",
                                 params: { changes: [{ uri: "file://#{root}/user.rb", type: 2 }] })
          refute_includes hover(server, uri, 1, 18), "private does not admit"
        end
      end
    end
  end
end
