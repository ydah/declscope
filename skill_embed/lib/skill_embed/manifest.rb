# frozen_string_literal: true

module SkillEmbed
  # Preserve byte spelling, including nested keys, block scalars and line endings.
  class Manifest
    BLOCK = /\A(\xEF\xBB\xBF)?(---[ \t\r]*\n)(.*?)(^---[ \t\r]*(?:\n|\z))/mn
    STAMP = /^x-embedded-(?:by|version|at|digest)[ \t]*:.*\n/

    def initialize(source)
      @source = source.b
      @block = BLOCK.match(@source)
      @body = @block ? @block[3] : ""
    end

    def fields
      @body.each_line.each_with_object({}) do |line, result|
        next if line.start_with?("#", "-", " ", "\t")

        key, _, value = line.partition(":").map(&:strip)
        next if key.empty? || value.empty?

        result[key] = value.sub(/\A(["'])(.*)\1\z/, '\2')
      end
    end

    def normalize
      return @source unless @block

      body = @body.gsub(STAMP, "")
      return @block[1].to_s + @block.post_match if body.strip.empty?

      @block[1].to_s + @block[2] + body + @block[4] + @block.post_match
    end

    def stamp(by:, version:, at:, digest:)
      entries = {by:, version:, at:, digest:}.map do |key, value|
        "x-embedded-#{key}: #{quote(value)}\n"
      end.join
      return "---\n#{entries}---\n".b + @source unless @block

      @block[1].to_s + @block[2] + @body.gsub(STAMP, "") + entries.b + @block[4] + @block.post_match
    end

    private

    def quote(value)
      return value if !value.empty? && value == value.strip && !value.match?(/[:#\n"'{}\[\],&*?|<>=!%@`]/)

      '"' + value.gsub(/[\\"\n]/) { |ch| ch == "\n" ? '\n' : "\\#{ch}" } + '"'
    end
  end
end
