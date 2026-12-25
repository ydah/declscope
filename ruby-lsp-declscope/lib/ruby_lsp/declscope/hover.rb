# frozen_string_literal: true

module RubyLsp
  module Declscope
    class Hover
      def initialize(addon, response_builder, dispatcher)
        @addon = addon
        @response_builder = response_builder
        dispatcher.register(self, :on_call_node_enter, :on_constant_read_node_enter,
                            :on_instance_variable_read_node_enter, :on_class_variable_read_node_enter)
      end

      def on_call_node_enter(node) = show(node.message_loc || node.location)
      def on_constant_read_node_enter(node) = show(node.location)
      def on_instance_variable_read_node_enter(node) = show(node.location)
      def on_class_variable_read_node_enter(node) = show(node.location)

      private

      # Ruby LSP does not pass the document URI to hover listeners, so the file is found by its contents.
      # An unsaved buffer matches no file and gets no hover.
      def show(location)
        query = @addon.query or return
        content = location.source_lines.join.b
        file = query.analysis.sources.find do |source|
          source.content.bytesize == content.bytesize && source.content.b == content
        end
        return unless file

        query.uses_at(file.path, location.start_line, location.start_column + 1).each do |use, site|
          @response_builder.push("```text\n#{query.explain_text(query.explain_use(use, site))}```",
                                 category: :documentation)
        end
      end
    end
  end
end
