# frozen_string_literal: true

Declscope::Pack.define("activesupport", version: 1) do
  applies_to gem: "activesupport", versions: ">= 6.1"

  block :included, self_is: :includer_body
  block :prepended, self_is: :includer_body
  block :class_methods, self_is: :includer_singleton
  block(/\A(?:before|after|around)_/, self_is: :instance)
  block :with_options, self_is: :same
  %i[set_callback rescue_from test setup teardown].each { |name| block name, self_is: :instance }

  macro(/\A(?:(?:skip|prepend|append)_)?(?:before|after|around)_/, uses: { positional: true, keywords: %i[if unless] })
  %i[set_callback setup teardown].each { |name| macro name, uses: { positional: true, keywords: %i[if unless] } }
  macro :with_options, uses: { keywords: %i[if unless] }
  macro :rescue_from, uses: { keywords: %i[with] }
  macro :delegate, uses: { keywords: %i[to] }, defines: { names: :positional, private_if: :private }
  macro :delegate_missing_to, uses: { positional: true }
end
