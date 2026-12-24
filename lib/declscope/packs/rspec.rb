# frozen_string_literal: true

Declscope::Pack.define("rspec", version: 1) do
  applies_to gem: "rspec-core", versions: ">= 3"

  # Example groups and examples run with a self of their own, also when a helper method opens them.
  %i[describe context it specify example before after around let let! subject subject!
     shared_examples shared_examples_for shared_context it_behaves_like include_examples].each do |name|
    block name, self_is: :unknown
  end

  # Predicate matchers: be_empty calls empty?, be_exist calls exists? and have_key calls has_key?.
  derive(/\Abe_(?:an?_)?(\w+)\z/, to: ['\1?', '\1s?'])
  derive(/\Ahave_(\w+)\z/, to: 'has_\1?')

  # The protocol of a custom matcher.
  hooks :matches?, :does_not_match?, :failure_message, :failure_message_when_negated,
        :supports_block_expectations?, :supports_value_expectations?
end
