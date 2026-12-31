# frozen_string_literal: true

module Declscope
  class Index
    class Collector < Prism::Visitor
      # Assignments that do not read the variable, unlike @count += 1.
      WRITES = %i[instance_variable_write_node instance_variable_target_node class_variable_write_node
                  class_variable_target_node].freeze
      VISIBILITIES = %i[public private protected module_function public_class_method private_class_method
                        public_constant private_constant].freeze
      ATTRS = %i[attr attr_reader attr_writer attr_accessor].freeze
      # Calls that return a new class or module, with its kind.
      BUILDERS = { ["Class", :new] => :class, ["Struct", :new] => :class, ["Data", :define] => :class,
                   ["Module", :new] => :module }.freeze
      MIXINS = %i[include extend prepend].freeze
      # Methods that Ruby calls on a mixin with the module that takes it.
      HOOKS = %i[included extended prepended].freeze
      # Methods that take code as a string.
      EVALS = %i[eval class_eval module_eval instance_eval].freeze
      SENDS = %i[send public_send].freeze
      # Calls that do more than reach a method, besides those of packs.
      SPECIAL = [*ATTRS, *MIXINS, *EVALS, *SENDS, :instance_variables].to_set.freeze
      ACCESSORS = %w[attr _accessor _reader _writer _internal assigns].freeze
      # What a declaration may be called. Most strings are prose, which a large project has too much of to keep.
      NAME = /\A(?:@{0,2}(?:[a-zA-Z_]|[^\x00-\x7F])(?:\w|[^\x00-\x7F])*[!?=]?|[^\w\s]{1,3})\z/
      # A name in a string whose text may be code: :name, .name, #name, name(, @name or Name::Name. Prose has file(s).
      MENTION = /(?:\W[#:]|\.)([a-z_[^\x00-\x7F]][\w[^\x00-\x7F]]*[!?]?)|(@{1,2}[a-z_[^\x00-\x7F]][\w[^\x00-\x7F]]*)|::([A-Z[^\x00-\x7F]][\w[^\x00-\x7F]]*)|(?<![\w[^\x00-\x7F]])([a-z_[^\x00-\x7F]][\w[^\x00-\x7F]]*[!?]?)\((?!e?s\))/

      def initialize(facts, file)
        @facts = facts
        @packs = file.packs
        @owner = "Object"
        @parents = []
        @nesting = []
        @level = @def_level = :instance
        @visibility = :private
      end

      def visit_program_node(node)
        node.locals.each { |name| @facts.reserve(name) }
        @global = node.statements.body.filter_map { |child| child.name.name if child.is_a?(Prism::DefNode) && child.receiver.nil? }
        super
      end

      def visit_class_node(node)
        body(node, :class, node.superclass)
      end

      def visit_module_node(node)
        body(node, :module)
      end

      def visit_singleton_class_node(node)
        if node.expression.is_a?(Prism::SelfNode) && !in_object?
          dup.enter_body(node.body, @owner, @parents, :singleton)
        elsif (owner = enclosing(node.expression) || reopened(node.expression))
          visit(node.expression)
          dup.enter_body(node.body, owner, [[owner, node.location.start_line]], :singleton, nesting: @nesting)
        else
          visit(node.expression)
          dup.unknown(node.body)
        end
      end

      # nesting: the modules that constants in the body are looked up in.
      def enter_body(body, owner, parents, def_level = :instance, nesting: parents.map(&:first))
        @owner = owner
        @parents = parents
        @nesting = nesting
        @def_level = def_level
        @level = :singleton
        @visibility = :public
        @unknown ||= @bound
        @method = @included = @base = @bound = nil
        visit(body)
      end

      def visit_def_node(node, visibility = nil, start = node.location)
        visit(node.receiver)
        return overriding(node) if @block
        if node.receiver && !node.receiver.is_a?(Prism::SelfNode)
          owner = enclosing(node.receiver)
          return owner ? dup.singleton_def(node, owner, start) : overriding(node)
        end

        if node.receiver && in_object?
          @facts.possible_use(node.name.to_s)
          return dup.enter_method(node, :instance)
        end

        level = node.receiver ? :singleton : @def_level
        visibility ||= node.receiver ? :public : @given || @visibility
        unless @packs.hook?(node.name)
          declare(:method, node.name, level, visibility, node.name_loc, start)
        end
        dup.enter_method(node, level)
      end

      # Whether self is an object, whose def self.name and class << self are its own and not its class's.
      def in_object? = @method && @level == :instance

      # A method of an object or of a class without a name, as in Class.new(Base) { def name }, may
      # override one of the project's.
      def overriding(node)
        @facts.possible_use(node.name.to_s) if @anonymous || node.receiver
        dup.unknown(node.body)
      end

      # def Klass.name inside Klass, which is def self.name.
      def singleton_def(node, owner, start)
        @owner = owner
        declare(:method, node.name, :singleton, :public, node.name_loc, start)
        enter_method(node, :singleton)
      end

      def enter_method(node, level)
        @level = level
        # A def that runs in a method defines a public one.
        @visibility, @given = :public, nil
        node.locals.each { |name| @facts.reserve(name) }
        @method = node.name
        @included = nil
        base = node.parameters&.requireds&.first if level == :singleton && HOOKS.include?(node.name)
        @base = base.is_a?(Prism::RequiredParameterNode) ? base.name : nil
        visit(node.parameters)
        visit(node.body)
      end

      # singleton_class.private :name, which is private :name in class << self.
      def singleton_macro(node, args)
        @def_level = :singleton
        @visibility = :public
        class_macro(node, args)
      end

      def visit_call_node(node)
        args = node.arguments&.arguments || []
        plain = @packs.plain?(node.name) { !SPECIAL.include?(node.name) && !node.name.end_with?(*ACCESSORS) }
        case node.receiver
        when nil, Prism::SelfNode
          return if !@method && !@block && class_macro(node, args)
          return dup.configured(node, args) if !@method && !@anonymous && @packs.configured?(node.name)

          scatter(args) if !plain && MIXINS.include?(node.name)
          args = local_call(node, args, plain)
        else
          return if !plain && base_body(node)
          return if singleton_class?(node.receiver) && dup.singleton_macro(node, args)

          mixins_into(node, args) unless plain
          visit(node.receiver)
          @facts.call_on_object(node.name)
          @facts.dynamic_use(@owner, :all) if !plain && @packs.rebind?(node.name) && !args.empty?
        end
        unless plain
          accessor_variables(node, args)
          evaluated_names(args.first) if EVALS.include?(node.name)
        end
        if node.receiver.nil? && @packs.runs?(node.name)
          bind_lambdas(args)
        else
          args.each { |argument| visit(argument) }
        end
        handle_block(node) if node.block
      end

      def visit_alias_method_node(node)
        symbol_use(node.old_name, @def_level)
        visit(node.new_name)
        copied(node.new_name, node.old_name, node) unless @method || @block
      end

      def visit_super_node(node)
        use(:method, @method, node.location, @level, :super) if @method
        super
      end

      def visit_forwarding_super_node(node)
        use(:method, @method, node.location, @level, :super) if @method
        super
      end

      def visit_call_operator_write_node(node)
        if node.receiver.is_a?(Prism::SelfNode)
          @facts.block_rename(@owner, node.read_name.to_s)
          @facts.block_rename(@owner, node.write_name.to_s)
          use(:method, node.read_name, node.message_loc)
          use(:method, node.write_name, node.message_loc)
        else
          @facts.call_on_object(node.read_name)
          @facts.call_on_object(node.write_name)
          visit(node.receiver)
        end
        visit(node.value)
      end
      alias visit_call_and_write_node visit_call_operator_write_node
      alias visit_call_or_write_node visit_call_operator_write_node

      # self.name or other.name on the left of a multiple assignment.
      def visit_call_target_node(node)
        if node.receiver.is_a?(Prism::SelfNode)
          use(:method, node.name, node.message_loc)
        else
          @facts.call_on_object(node.name)
          visit(node.receiver)
        end
      end

      def visit_block_node(node)
        dup.enter_block(node, !@method && !@bound)
      end
      alias visit_lambda_node visit_block_node

      def enter_block(node, unknown, level = @level)
        node.locals.each { |name| @facts.reserve(name) }
        @block = true
        @unknown ||= unknown
        @level = level
        visit(node.parameters)
        visit(node.body)
      end

      # A block that runs on an instance, as the body of a method does.
      def enter_bound(block)
        @bound = true
        @included = nil
        enter_block(block, false, :instance)
      end

      def enter_anonymous(block)
        @anonymous = true
        enter_block(block, true)
      end

      # A macro of uses.callbacks in a block such as transaction do. Whatever runs the block, it names methods of the class.
      def configured(node, args)
        @unknown = false
        callback(node, @packs.macro(node.name), args)
        handle_block(node) if node.block
      end

      # A block that receives each module of a literal list.
      def enter_listed(block, modules)
        @listed = { block.parameters.parameters.requireds.first.name => modules }
        enter_same(block)
      end

      # A block that runs on the same object. In the body of a class it goes on with the body.
      def enter_same(block)
        return enter_block(block, false) if @method

        block.locals.each { |name| @facts.reserve(name) }
        visit(block.parameters)
        visit(block.body)
      end

      def unknown(node)
        @unknown = @block = @anonymous = true
        visit(node)
      end

      # The subclass references its superclass, so relation scopes see a descendant.
      def enter_superclass(node, owner)
        @owner = owner
        visit(node)
      end

      # hook: the method that runs the code on the module that takes the mixin.
      def enter_included(node, hook)
        @included = hook
        @visibility = :public
        @method = @block = @base = nil
        visit(node)
      end

      def visit_symbol_node(node)
        @facts.possible_use(node.unescaped)
      end

      # The whole string may be a name, and its text may be code that has @name, :name or Name::Name, or calls .name or name(.
      # RuboCop's node patterns call methods as in (send #name? _).
      # A # at the start or after a word is a heading such as describe "#name".
      def visit_string_node(node)
        text = node.unescaped
        return unless text.valid_encoding?

        @facts.possible_use(text) if text.match?(NAME)
        return unless text.match?(/[#.@:(]/)

        text.scan(MENTION) { |names| @facts.possible_use(names.compact.first) }
      end

      def visit_constant_read_node(node)
        use(:constant, node.name, node.location, :singleton)
      end

      def visit_constant_path_node(node)
        visit(node.parent)
        path = constant_path(node)
        # The parent of self.class::NAME is known only at run time.
        path ? use(:constant, path, node.name_loc, :singleton) : @facts.possible_use(node.name.to_s)
      end

      def visit_constant_write_node(node)
        # A target in a multiple assignment has no name location of its own.
        name_loc = node.respond_to?(:name_loc) ? node.name_loc : node.location
        declare(:constant, node.name, :singleton, :public, name_loc, node.location, @nesting.first || "")
        assigned(node, [*@nesting.first, node.name].join("::")) if node.respond_to?(:value)
      end
      alias visit_constant_target_node visit_constant_write_node
      alias visit_constant_or_write_node visit_constant_write_node
      alias visit_constant_and_write_node visit_constant_write_node
      alias visit_constant_operator_write_node visit_constant_write_node

      def visit_constant_path_write_node(node)
        name = constant_path(node.target)
        if name
          owner, _, constant = name.delete_prefix("::").rpartition("::")
          declare(:constant, constant, :singleton, :public, node.target.name_loc, node.location, owner)
        end
        visit(node.target.parent)
        name ? assigned(node, name.delete_prefix("::")) : visit(node.value)
      end
      def visit_constant_path_target_node(node)
        name = constant_path(node)
        if name
          owner, _, constant = name.delete_prefix("::").rpartition("::")
          declare(:constant, constant, :singleton, :public, node.name_loc, node.location, owner)
        end
        visit(node.parent)
      end

      alias visit_constant_path_or_write_node visit_constant_path_write_node
      alias visit_constant_path_and_write_node visit_constant_path_write_node
      alias visit_constant_path_operator_write_node visit_constant_path_write_node

      def visit_instance_variable_read_node(node)
        use(:ivar, node.name, node.location)
      end

      def visit_class_variable_read_node(node)
        use(:cvar, node.name, node.location, :singleton)
      end

      def visit_instance_variable_write_node(node)
        variable_write(node, :ivar, @level)
      end
      alias visit_instance_variable_and_write_node visit_instance_variable_write_node
      alias visit_instance_variable_or_write_node visit_instance_variable_write_node
      alias visit_instance_variable_operator_write_node visit_instance_variable_write_node
      alias visit_instance_variable_target_node visit_instance_variable_write_node

      def visit_class_variable_write_node(node)
        variable_write(node, :cvar, :singleton)
      end
      alias visit_class_variable_and_write_node visit_class_variable_write_node
      alias visit_class_variable_or_write_node visit_class_variable_write_node
      alias visit_class_variable_operator_write_node visit_class_variable_write_node
      alias visit_class_variable_target_node visit_class_variable_write_node

      private

      def variable_write(node, kind, level)
        location = node.respond_to?(:name_loc) ? node.name_loc : node.location
        declare(kind, node.name, level, :private, location, node.location) unless @unknown || includers?(kind, level)
        use(kind, node.name, location, level, WRITES.include?(node.type) ? :write : nil)
        visit(node.value) if node.respond_to?(:value)
      end

      def body(node, kind, superclass = nil)
        node.locals.each { |name| @facts.reserve(name) }
        path = node.constant_path
        raw = constant_path(path)
        unless raw
          visit(superclass)
          return dup.unknown(node.body)
        end

        name = if path.is_a?(Prism::ConstantReadNode) && !@nesting.empty?
                 -"#{@nesting.first}::#{raw}"
               elsif !@nesting.empty? && !raw.start_with?("::")
                 @facts.compact_name(@nesting, raw)
               else
                 -raw.delete_prefix("::")
               end
        owner, _, constant = name.rpartition("::")
        location = path.respond_to?(:name_loc) ? path.name_loc : path.location
        declare(:constant, constant, :singleton, :public, location, node.location, owner)
        @facts.define_module(name, kind)
        # What Ruby says about its own classes and a project that reopens them does not repeat.
        @packs.ancestry(name).each { |relation, target| @facts.inherit(name, relation, target, nil) }
        if superclass
          if builder(superclass) == :class
            inherit_built(name, superclass)
          else
            parent = superclass.is_a?(Prism::SelfNode) ? "::#{@owner}" : constant_path(superclass)
            @facts.inherit(name, :superclass, parent, @nesting)
          end
          dup.enter_superclass(superclass, name)
        end
        dup.enter_body(node.body, name, [[name, node.location.start_line]] + @parents)
      end

      # Read Name = Class.new(Parent) { ... } and its like as the definition of Name.
      def assigned(node, name)
        call = node.value
        # Name = _ = Struct.new { ... } hides the value from a type checker.
        call = call.value while call.is_a?(Prism::LocalVariableWriteNode)
        kind = builder(call) unless @unknown || @method
        return visit(node.value) unless kind

        name = -name
        @facts.define_module(name, kind)
        inherit_built(name, call) if kind == :class
        visit(call.receiver)
        @facts.possible_use(call.name.to_s)
        call.arguments&.arguments&.each { |arg| dup.enter_superclass(arg, name) }
        return visit(call.block) unless call.block.is_a?(Prism::BlockNode)

        call.block.locals.each { |local| @facts.reserve(local) }
        # The block keeps the constants of the code around it.
        dup.enter_body(call.block.body, name, [[name, node.location.start_line]] + @parents, nesting: @nesting)
      end

      def builder(node)
        return unless node.is_a?(Prism::CallNode) && node.receiver

        BUILDERS[[constant_path(node.receiver)&.delete_prefix("::"), node.name]]
      end

      def inherit_built(name, call)
        factory = constant_path(call.receiver).delete_prefix("::")
        return @facts.inherit(name, :superclass, factory, nil) unless factory == "Class"

        parent = call.arguments&.arguments&.first
        @facts.inherit(name, :superclass, constant_path(parent), @nesting) if parent
      end

      # The module around the code that a constant names, if it is one of them.
      def enclosing(receiver)
        path = constant_path(receiver)&.delete_prefix("::")
        path && @nesting.find { |name| name == path || name.end_with?("::#{path}") }
      end

      # The module that Klass.class_eval or class << Klass opens at the top level, where the name is a full one.
      def reopened(receiver)
        constant_path(receiver)&.delete_prefix("::") if @nesting.empty? && !@method && !@block
      end

      def constant_path(node)
        case node
        when Prism::ConstantReadNode then node.name.to_s
        when Prism::ConstantPathNode, Prism::ConstantPathTargetNode
          prefix = node.parent ? constant_path(node.parent) : ""
          "#{prefix}::#{node.name}" if prefix
        end
      end

      def declare(kind, name, level, visibility, location, start, owner = @owner)
        # A prepended hook defines methods below the mixin, where the class's own take precedence.
        return if kind == :method && @included == :prepended

        visibility = :public if visibility == :module_function
        name = name.is_a?(Symbol) ? name.name : -name
        decl = Declaration.new(kind, owner, name, level, visibility, nil, Location.from(location),
                               Location.from(start), @parents)
        @facts.declare(decl, initializer: @method == :initialize)
      end

      def use(kind, name, location, level = @level, via = nil)
        name = name.is_a?(Symbol) ? name.name : -name
        # A constant is looked up in the modules around it, whatever self is. Code outside them cannot
        # reach a private one, and tests have many such blocks.
        return @facts.possible_use(name) if (@unknown && (kind != :constant || @nesting.empty?) && !global?(name)) || includers?(kind, level)

        @facts.use(kind, @owner, name, level, via, kind == :constant ? @nesting : nil, location)
      end

      # Whether every object has the method, as the file defines it at the top level. A block of a Rakefile
      # calls it whatever self is.
      def global?(name) = @owner == "Object" && @global.include?(name)

      # Whether the variable is one of the module that takes the mixin, which its ClassMethods may read.
      def includers?(kind, level) = @included && kind == :ivar && level == :singleton

      def local_call(node, args, plain)
        via = if @included then :included
              elsif @bound then :block
              elsif node.receiver then :self
              end
        use(:method, node.name, node.message_loc || node.location, @level, via)
        # A macro of the project or a gem may tie a variable to a name, as in option :user.
        symbols(args) { |name| @facts.block_rename(@owner, "@#{name.delete("!?")}") } unless @method || @block
        return args if plain

        @packs.derived(node.name).each { |name| @facts.possible_use(name) }
        # attr_reader name in a block that receives each name, for one.
        @facts.dynamic_use(@owner, :ivar) if node.name == :instance_variables || ATTRS.include?(node.name)
        reflective_use(node, args)
      end

      def class_macro(node, args)
        case node.name
        when *VISIBILITIES then visibility(node, args)
        when *ATTRS then attributes(node, @visibility, node.location)
        when :include, :extend, :prepend
          mixins(node.name, args)
        when :alias_method
          visit(args.first)
          symbol_use(args.last, @def_level) if args.size > 1
          copied(*args, node) if args.size == 2
        when :define_method
          named(args.first, @given || @visibility, node)
          return false
        else
          self_is = @packs.block(node.name, nil)
          if %i[includer_body includer_singleton].include?(self_is) && node.block.is_a?(Prism::BlockNode)
            concern_block(self_is, node)
          else
            macro = @packs.macro(node.name)
            return false unless macro

            callback(node, macro, args)
            handle_block(node) if node.block
          end
        end
        true
      end

      def mixins(kind, args)
        kind = { include: :extend, prepend: :extend_first }.fetch(kind, kind) if @def_level == :singleton
        args.reverse_each do |arg|
          @facts.inherit(@owner, @included ? [@included, kind] : kind, mixin(arg), @nesting)
          scatter([arg]) unless mixin(arg)
          visit(arg)
        end
      end

      def mixin(arg) = arg.is_a?(Prism::SelfNode) ? @owner : constant_path(arg)

      # Klass.include Mixin outside methods, where loading the file runs it. A resolver finds Klass.
      # In def self.included(base), base.include Mixin goes to each includer.
      def mixins_into(node, args)
        kind = node.name
        if SENDS.include?(kind) && args.first.is_a?(Prism::SymbolNode)
          kind, args = args.first.unescaped.to_sym, args.drop(1)
        end
        return unless MIXINS.include?(kind)

        if base?(node.receiver)
          args.reverse_each do |arg|
            target = mixin(arg)
            @facts.inherit(@owner, [@method, kind], target, @nesting) if target
          end
          return
        end
        return scatter(args) if @method

        receiver = node.receiver
        # Klass.singleton_class.include Mixin, which is Klass.extend Mixin.
        if receiver.is_a?(Prism::CallNode) && receiver.name == :singleton_class && receiver.receiver
          return scatter(args) unless (kind = { include: :extend, prepend: :extend_first }[kind])

          receiver = receiver.receiver
        end
        receivers = if receiver.is_a?(Prism::LocalVariableReadNode)
                      @listed&.fetch(receiver.name, nil)
                    elsif !@block && (path = constant_path(receiver))
                      [path]
                    end
        return scatter(args) unless receivers

        receivers.each do |name|
          args.reverse_each do |arg|
            target = mixin(arg)
            @facts.inherit([name], kind, target, @nesting) if target
          end
        end
      end

      # Mixins that some object takes, which nothing here can tell.
      def scatter(nodes)
        nodes.each { |node| (path = constant_path(node)) ? @facts.scattered << [path, @nesting] : scatter(node.compact_child_nodes) }
      end

      def singleton_class?(node)
        !@method && !@block && @def_level == :instance && node.is_a?(Prism::CallNode) && node.name == :singleton_class &&
          (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode))
      end

      # Klass.attr_reader :name, mattr_accessor :name and their like tie a variable to each name.
      # In tests of Rails controllers, assigns(:name) reads @name.
      def accessor_variables(node, args)
        macro = node.name
        macro = args.first.unescaped if SENDS.include?(macro) && args.first.is_a?(Prism::SymbolNode)
        return unless macro.end_with?(*ACCESSORS)

        names = args.grep(Prism::SymbolNode).map(&:unescaped)
        names.product(%w[@ @@ @_]) { |name, sigil| @facts.possible_use("#{sigil}#{name}") }
      end

      # Every word of a string that runs as code may be a name.
      def evaluated_names(code)
        parts = code.is_a?(Prism::InterpolatedStringNode) ? code.parts : [code]
        parts.grep(Prism::StringNode).map(&:unescaped).select(&:valid_encoding?).each do |text|
          text.scan(/@{0,2}[A-Za-z_[^\x00-\x7F]][\w[^\x00-\x7F]]*[!?]?/) { |name| @facts.possible_use(name) }
        end
      end

      # In def self.included(base), base.class_eval { ... } runs like a concern's included block.
      def base_body(node)
        return unless node.name == :class_eval && node.block.is_a?(Prism::BlockNode) && base?(node.receiver)

        node.block.locals.each { |name| @facts.reserve(name) }
        dup.enter_included(node.block.body, @method)
        true
      end

      def base?(node) = @base && node.is_a?(Prism::LocalVariableReadNode) && node.name == @base

      # The modules in [A, B].each { |mod| ... }, if the call is of that form.
      def listed_modules(node)
        return unless %i[each reverse_each].include?(node.name) && node.receiver.is_a?(Prism::ArrayNode)
        return unless node.block.parameters.is_a?(Prism::BlockParametersNode)
        return unless node.block.parameters.parameters&.requireds&.first.is_a?(Prism::RequiredParameterNode)

        paths = node.receiver.elements.map { |element| constant_path(element) }
        paths if paths.all?
      end

      def concern_block(self_is, node)
        body = node.block.body
        return dup.enter_included(body, node.name == :prepended ? :prepended : :included) if self_is == :includer_body

        name = "#{@owner}::ClassMethods"
        @facts.define_module(name, :module)
        dup.enter_body(body, name, @parents)
      end

      def visibility(node, args)
        if args.empty?
          @visibility = node.name if %i[private public protected module_function].include?(node.name)
          return
        end

        name = node.name.to_s
        level = case name
                when /_constant$/ then :constant
                when /_class_method$/ then :singleton
                else @def_level
                end
        value = name == "module_function" ? :public : name.split("_").first.to_sym
        call = Location.from(node.location) if level == :constant
        args = args.map { |arg| arg.is_a?(Prism::SplatNode) && arg.expression || arg }
        # public(*Report.private_instance_methods), for one.
        @facts.dynamic_use(@owner, :visibility) if value == :public && node.arguments.arguments.zip(args).any? { |arg, list| arg != list && !list.is_a?(Prism::ArrayNode) }
        args.flat_map { |arg| arg.is_a?(Prism::ArrayNode) ? arg.elements : [arg] }.each do |arg|
          case arg
          when Prism::DefNode then visit_def_node(arg, value, node.location)
          when Prism::SymbolNode, Prism::StringNode
            side = level == :singleton && module_function?(arg.unescaped) ? :instance : level
            @facts.visibility(@owner, side, arg.unescaped, value, Location.from(literal_location(arg)), call)
          when Prism::CallNode
            next attributes(arg, value, node.location) if ATTRS.include?(arg.name)

            # Such as private delegate(:name, to: :user) and private memoize def name.
            @given = value
            visit(arg)
            @given = nil
          else visit(arg)
          end
        end
      end

      # Below module_function, a method of the module itself is the one that def declares.
      def module_function?(name) = @visibility == :module_function && !@facts.members.key?([@owner, :singleton, name])

      # An alias keeps the visibility that the method has by then.
      def copied(name, original, node)
        return unless [name, original].all? { |arg| arg.is_a?(Prism::SymbolNode) || arg.is_a?(Prism::StringNode) }

        known = @facts.members[[@owner, @def_level, original.unescaped]]&.last
        visibility = known.first == :declare ? known[1].visibility : known[1] if known
        named(name, @given || visibility || :public, node)
      end

      # Declare a method that a call names, unless the file also defines it with def.
      def named(name, visibility, node)
        return unless name.is_a?(Prism::SymbolNode) || name.is_a?(Prism::StringNode)

        method = name.unescaped
        return if @packs.hook?(method.to_sym) || @facts.members[[@owner, @def_level, method]]&.any? { |event, _| event == :declare }

        @facts.block_rename(@owner, method)
        declare(:method, method, @def_level, visibility, literal_location(name), node.location)
      end

      def attributes(node, visibility, start)
        node.arguments&.arguments&.each do |arg|
          unless arg.is_a?(Prism::SymbolNode) || arg.is_a?(Prism::StringNode)
            visit(arg)
            @facts.dynamic_use(@owner, :ivar)
            next
          end
          name = arg.unescaped
          @facts.block_rename(@owner, "@#{name}")
          use(:ivar, "@#{name}", literal_location(arg), @def_level)
          names = []
          names << name unless node.name == :attr_writer
          names << "#{name}=" unless %i[attr attr_reader].include?(node.name)
          names.each do |method|
            declare(:method, method, @def_level, visibility, literal_location(arg), start)
            @facts.block_rename(@owner, method)
          end
        end
      end

      def handle_block(node)
        block = node.block
        return visit(block) unless block.is_a?(Prism::BlockNode)

        listed = listed_modules(node)
        return dup.enter_listed(block, listed) if listed

        if %i[class_eval module_eval].include?(node.name) && block.parameters.nil? && (owner = reopened(node.receiver))
          block.locals.each { |name| @facts.reserve(name) }
          return dup.enter_body(block.body, owner, [[owner, node.location.start_line]], nesting: @nesting)
        end

        self_is = @packs.block(node.name, node.receiver && constant_path(node.receiver))
        if self_is == :same
          dup.enter_same(block)
        elsif self_is == :instance && !defined_elsewhere?(node)
          dup.enter_bound(block)
        elsif (self_is && self_is != :instance) || node.name == :define_method || @packs.rebind?(node.name)
          dup.enter_anonymous(block)
        else
          visit(block)
        end
      end

      # Whether define_method gives the method to another module, as in Klass.define_method or in an
      # instance method of ClassMethods.
      def defined_elsewhere?(node)
        return false if base?(node.receiver)

        !(node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)) || (@method && @level == :instance)
      end

      # The symbols among arguments, also in arrays and as keys.
      def symbols(nodes, &block)
        nodes.each do |node|
          case node
          when Prism::SymbolNode then block.call(node.unescaped)
          when Prism::ArrayNode then symbols(node.elements, &block)
          when Prism::KeywordHashNode, Prism::HashNode then symbols(node.elements.grep(Prism::AssocNode).map(&:key), &block)
          end
        end
      end

      def reflective_use(node, args)
        kind = @packs.reflection(node.name)
        @facts.dynamic_use(@owner, :all) if @packs.evaluates?(node.name) && !args.empty?
        return args unless %i[method ivar].include?(kind) && !args.empty?

        first = args.first
        if first.is_a?(Prism::SymbolNode)
          use(kind, first.unescaped, literal_location(first), @level, :reflection)
          args.drop(1)
        else
          kind = :public_method if node.name == :public_send || (node.name == :respond_to? && args.one?)
          @facts.dynamic_use(@owner, kind, *ends(first)) unless first.is_a?(Prism::StringNode)
          args
        end
      end

      # What a name put together as in "fetch_#{model}!" starts and ends with, if the text shows either.
      def ends(node)
        return unless node.is_a?(Prism::InterpolatedStringNode) || node.is_a?(Prism::InterpolatedSymbolNode)

        ends = [node.parts.first, node.parts.last].map { |part| part.is_a?(Prism::StringNode) ? -part.unescaped.b : "" }
        ends unless ends.all?(&:empty?)
      end

      def callback(node, macro, args)
        args.each do |arg|
          if arg.is_a?(Prism::KeywordHashNode)
            arg.elements.each do |entry|
              if entry.is_a?(Prism::AssocNode) && entry.key.is_a?(Prism::SymbolNode) &&
                 macro.keywords.include?(entry.key.unescaped)
                symbol_use(entry.value, :instance)
              else
                visit(entry)
              end
            end
          elsif macro.positional == :first ? arg.equal?(args.first) : macro.positional
            symbol_use(arg, :instance)
          else
            visit(arg)
          end
        end
        generated(node, macro, args) if macro.defines
      end

      # Declare the methods a macro such as delegate generates from its symbol arguments.
      def generated(node, macro, args)
        options = args.last.is_a?(Prism::KeywordHashNode) ? keyword_values(args.last) : {}
        prefix = case (value = options["prefix"])
                 when nil, Prism::FalseNode, Prism::NilNode then ""
                 when Prism::TrueNode then options["to"].is_a?(Prism::SymbolNode) ? "#{options['to'].unescaped}_" : nil
                 when Prism::SymbolNode, Prism::StringNode then "#{value.unescaped}_"
                 end
        return unless prefix

        # The macro evaluates a string, where a private above it does not count, and returns the names
        # for one in front of it.
        visibility = options[macro.private_if].is_a?(Prism::TrueNode) || @given == :private ? :private : :public
        args.each do |arg|
          next unless arg.is_a?(Prism::SymbolNode)

          name = "#{prefix}#{arg.unescaped}"
          @facts.block_rename(@owner, name)
          declare(:method, name, @def_level, visibility, literal_location(arg), node.location)
          @facts.generated(@owner, @def_level, name, visibility, node.name)
        end
      end

      def keyword_values(hash)
        hash.elements.each_with_object({}) do |entry, values|
          next unless entry.is_a?(Prism::AssocNode) && entry.key.is_a?(Prism::SymbolNode)

          values[entry.key.unescaped] = entry.value
        end
      end

      def literal_location(node)
        node.respond_to?(:content_loc) ? node.content_loc : node.value_loc
      end

      def symbol_use(arg, level)
        if arg.is_a?(Prism::SymbolNode)
          use(:method, arg.unescaped, literal_location(arg), level, :symbol)
        elsif (code = lambda_of(arg))
          # In place of a method's name, a lambda runs on the object too.
          dup.enter_bound(code)
        else
          visit(arg)
        end
      end

      # A macro of uses.blocks runs lambdas on the instance too, as in expose :name, if: -> { shown? }.
      def bind_lambdas(args)
        args.flat_map { |arg| arg.is_a?(Prism::KeywordHashNode) ? arg.elements : [arg] }.each do |arg|
          code = lambda_of(arg.is_a?(Prism::AssocNode) ? arg.value : arg)
          code ? dup.enter_bound(code) : visit(arg)
        end
      end

      # The code of -> { }, proc { } or Proc.new { }.
      def lambda_of(node)
        return node if node.is_a?(Prism::LambdaNode)
        return unless node.is_a?(Prism::CallNode) && node.block.is_a?(Prism::BlockNode)

        node.block if node.receiver ? node.name == :new && constant_path(node.receiver)&.delete_prefix("::") == "Proc" : %i[proc lambda].include?(node.name)
      end
    end
  end
end
