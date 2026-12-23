# frozen_string_literal: true

module Declscope
  module Rule
    BOUNDARY = "boundary"
    QUALIFY = "qualify"
    SURPLUS = "surplus"
    UNUSED = "unused"
    DIRECTIVE = "directive"
    FILTER = "filter"
    OVERPUBLIC = "overpublic"
    UNREFERENCED = "unreferenced"

    ALL = [BOUNDARY, QUALIFY, SURPLUS, UNUSED, DIRECTIVE, FILTER].freeze
    # Suggestions of commands of their own. A bare ignore leaves them.
    ADVICE = [OVERPUBLIC, UNREFERENCED].freeze
    NAMES = (ALL + ADVICE).freeze
    MODES = {
      BOUNDARY => %w[on off],
      QUALIFY => %w[never always ondemand],
      SURPLUS => %w[strict loose off],
      UNUSED => %w[strict loose off],
      "fix_scope" => %w[narrowest shared],
      "compat" => %w[none declscope]
    }.freeze
  end
end
