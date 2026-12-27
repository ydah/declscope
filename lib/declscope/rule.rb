# frozen_string_literal: true

module Declscope
  # A hint for a word that is not one of words, or an empty string. A block says how to write the word.
  def self.suggest(word, words)
    close = DidYouMean::SpellChecker.new(dictionary: words).correct(word).first if defined?(DidYouMean)
    close ? ". Did you mean #{block_given? ? yield(close) : close}?" : ""
  end

  def self.count(number, noun, plural = "#{noun}s") = "#{number} #{number == 1 ? noun : plural}"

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
