# frozen_string_literal: true

# Action Pack, Active Record, Active Model and Active Job.
Declscope::Pack.define("rails", version: 1) do
  applies_to gem: "rails", versions: ">= 6.1"

  block :validate, self_is: :instance
  macro :validate, uses: { positional: true, keywords: %i[if unless] }
  macro(/\Avalidates(?:_|\z)/, uses: { keywords: %i[if unless] })
  macro :helper_method, uses: { positional: true }
  macro :retry_on, uses: { keywords: %i[if unless] }
  macro :discard_on, uses: { keywords: %i[if unless] }
end
