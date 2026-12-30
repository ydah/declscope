# frozen_string_literal: true

# declscope:namespace ../measure

require "prism"

module Declscope
  class Measure
    # What calls in the body of a class have: names, as in step :work, and in their blocks and lambdas other calls.
    class Macros < Prism::Visitor
      # Those that name what they declare or change.
      OTHERS = %i[private private_class_method protected public public_class_method module_function
                  attr attr_reader attr_writer attr_accessor define_method alias_method undef_method remove_method ruby2_keywords].freeze
      private_constant :OTHERS

      attr_reader :names, :calls

      def initialize(packs)
        super()
        @packs = packs
        @names, @calls = Array.new(2) { Hash.new { |found, macro| found[macro] = [] } }
      end

      def visit_def_node(_node) = nil

      def visit_call_node(node)
        return super if node.receiver

        unless OTHERS.include?(node.name)
          node.arguments&.arguments&.each { |arg| @names[node.name] << arg.unescaped if arg.is_a?(Prism::SymbolNode) }
        end
        @calls[@macro] << node.name.name if @macro
        around = @macro
        @macro = (node.name unless @packs.block(node.name, nil))
        super
        @macro = around
      end
    end
    private_constant :Macros

    private

    # The macros of the project that seem to take names of private methods or to run blocks on an instance, with the
    # number of methods without another use that show it.
    def macros
      given, named, called = Array.new(3) { Hash.new(0) }
      @files.values.flatten.each do |file|
        idle = @sites.fetch(file.path, []).select { |site| site.idle? && unseen?(site.decl) }.to_set { |site| site.decl.name }
        next if idle.empty? || file.test?

        visitor = Macros.new(file.packs)
        Prism.parse(file.content).value.accept(visitor)
        visitor.names.each do |macro, names|
          given[macro] += names.size
          named[macro] += names.count { |name| idle.include?(name) }
        end
        visitor.calls.each { |macro, names| called[macro] += names.uniq.count { |name| idle.include?(name) } }
      end
      { callbacks: named.select { |macro, methods| methods * 2 > given[macro] }, blocks: called }.transform_values do |found|
        found.select { |_, methods| methods > 2 }.map { |macro, methods| { macro:, methods: } }
             .sort_by { |row| [-row[:methods], row[:macro]] }
      end
    end

    # Whether it is a method that only an instance of a class of the project has and can call without a receiver.
    def unseen?(decl) = decl.kind == :method && decl.visibility == :private && decl.level == :instance && decl.owner != "Object"
  end
end
