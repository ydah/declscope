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
