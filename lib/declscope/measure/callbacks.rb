# frozen_string_literal: true

# declscope:namespace ../measure

require "prism"

module Declscope
  class Measure
    # The names that calls such as step :work have in the body of a class.
    class Macros < Prism::Visitor
      # Those that name what they declare or change.
      OTHERS = %i[private private_class_method protected public public_class_method module_function
                  attr attr_reader attr_writer attr_accessor define_method alias_method undef_method remove_method ruby2_keywords].freeze
      private_constant :OTHERS

      attr_reader :names

      def initialize
        super
        @names = Hash.new { |names, macro| names[macro] = [] }
      end

      def visit_def_node(_node) = nil

      def visit_call_node(node)
        if node.receiver.nil? && !OTHERS.include?(node.name)
          node.arguments&.arguments&.each { |arg| @names[node.name] << arg.unescaped if arg.is_a?(Prism::SymbolNode) }
        end
        super
      end
    end
    private_constant :Macros

    private

    # The macros most of whose symbols name a private method of the file without a use, with the number of these.
    def callbacks
      given = Hash.new(0)
      found = Hash.new(0)
      @files.each_value do |files|
        files.each do |file|
          idle = @sites.fetch(file.path, []).select { |site| site.idle? && site.decl.kind == :method && site.decl.visibility == :private }
                       .to_set { |site| site.decl.name }
          next if idle.empty? || file.test?

          visitor = Macros.new
          Prism.parse(file.content).value.accept(visitor)
          visitor.names.each do |macro, names|
            given[macro] += names.size
            found[macro] += names.count { |name| idle.include?(name) }
          end
        end
      end
      found.select { |macro, methods| methods > 2 && methods * 2 > given[macro] }
           .map { |macro, methods| { macro:, methods: } }.sort_by { |row| [-row[:methods], row[:macro]] }
    end
  end
end
