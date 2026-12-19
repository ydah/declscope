# frozen_string_literal: true

module Declscope
  class Config
    class Filter
      attr_reader :dir

      def initialize(dir, settings)
        @dir = dir
        @only = settings.fetch("only", []).map { |glob| compile(glob) }
        @omit = settings.fetch("omit", []).map { |glob| compile(glob) }
      end

      def restricted? = !@only.empty?
      def admits?(path) = !restricted? || @only.any? { |pattern| pattern.match?(path) }
      def omitted?(path) = @omit.any? { |pattern| pattern.match?(path) }

      private

      def compile(glob)
        raise ArgumentError, "filter #{glob.inspect} cannot leave its directory" if glob.split("/").include?("..")

        anchored = glob.start_with?("/", "./") ||
                   (!glob.start_with?("**/") && glob.delete_suffix("/").include?("/"))
        glob = glob.sub(%r{\A(?:\.?/)+}, "")
        glob += "**" if glob.end_with?("/")
        prefix = anchored ? "\\A#{Regexp.escape(File.join(dir, ""))}" : "(?:\\A|/)"
        wildcards = { "**/" => "(?:.*/)?", "**" => ".*", "*" => "[^/]*", "?" => "[^/]" }
        body = glob.split(%r{(\*\*/|\*\*|\*|\?)}).map { |part| wildcards.fetch(part) { Regexp.escape(part) } }.join
        Regexp.new("#{prefix}#{body}\\z")
      end
    end
  end
end
