# frozen_string_literal: true

Declscope::Pack.define("ruby", version: 1) do
  hooks :initialize, :initialize_copy, :initialize_clone, :initialize_dup, :respond_to_missing?,
        :method_missing, :included, :extended, :prepended, :inherited, :const_missing, :const_added,
        :method_added, :method_removed, :method_undefined, :singleton_method_added,
        :singleton_method_removed, :singleton_method_undefined, :append_features, :prepend_features,
        :extend_object, :marshal_dump, :marshal_load, :_dump, :_load

  rebind :instance_eval, :instance_exec, :class_eval, :module_eval, :class_exec, :module_exec
  evaluate :eval, :class_eval, :instance_eval, :module_eval

  reflect :send, :__send__, :public_send, :method, :respond_to?, kind: :method
  reflect :instance_variable_get, :instance_variable_set, :instance_variable_defined?, :remove_instance_variable, kind: :ivar

  %i[def_delegator def_delegators def_instance_delegator def_instance_delegators].each { |name| macro name, uses: { positional: :first } }

  block :define_method, self_is: :instance
  %i[each each_with_index each_with_object each_pair each_key each_value each_slice each_cons reverse_each
     times upto downto step map flat_map filter_map select reject to_h tap then].each { |name| block name, self_is: :same }
  block :new, receivers: %w[Class Module Struct], self_is: :unknown
  block :define, receivers: %w[Data], self_is: :unknown

  %w[Integer Float Rational Complex BigDecimal].each { |name| inherits name, superclass: "Numeric" }
  %w[Array Hash Range Struct Set Dir IO Enumerator].each { |name| inherits name, include: "Enumerable" }
  %w[String Numeric Time Date].each { |name| inherits name, include: "Comparable" }
  inherits "DateTime", superclass: "Date"
  inherits "File", superclass: "IO"
  inherits "Class", superclass: "Module"
end
