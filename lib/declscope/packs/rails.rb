# frozen_string_literal: true

# Action Pack, Active Record, Active Model and Active Job.
Declscope::Pack.define("rails", version: 1) do
  applies_to gem: "rails", versions: ">= 6.1"

  %i[validate etag initializer periodically queue_as queue_with_priority content_security_policy
     permissions_policy].each { |name| block name, self_is: :instance }
  macro :validate, uses: { positional: true, keywords: %i[if unless] }
  macro(/\Avalidates(?:_|\z)/, uses: { keywords: %i[if unless] })
  %i[helper_method layout periodically].each { |name| macro name, uses: { positional: true } }
  macro :rate_limit, uses: { keywords: %i[to within by with if unless] }
  macro :allow_browser, uses: { keywords: %i[block if unless] }
  macro :default, uses: { keywords: %i[from to cc bcc reply_to subject] }
  macro :retry_on, uses: { keywords: %i[if unless] }
  macro :discard_on, uses: { keywords: %i[if unless] }
end
