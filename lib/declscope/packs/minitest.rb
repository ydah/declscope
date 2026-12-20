# frozen_string_literal: true

Declscope::Pack.define("minitest", version: 1) do
  applies_to gem: "minitest", versions: ">= 5"

  hooks :setup, :teardown, :before_setup, :after_teardown
end
