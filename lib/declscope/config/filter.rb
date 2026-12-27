# frozen_string_literal: true

module Declscope
  class Config
    class Filter
      attr_reader :dir

      def initialize(dir, settings)
        @dir = dir
        @only, @omit = %w[only omit].map { |list| settings.fetch(list, []).to_h { |glob| [glob, compile(glob)] } }
      end

      def restricted? = !@only.empty?
      def admits?(path) = !restricted? || @only.each_value.any? { |pattern| pattern.match?(path) }
      def omitted?(path) = @omit.each_value.any? { |pattern| pattern.match?(path) }

      # An only pattern without a file leaves out what it was meant for. An omit pattern without one is
      # harmless, such as coverage/**, unless it names a directory of sources.
      def warnings(paths)
        own = paths.select { |path| path.start_with?(File.join(dir, "")) }
        own = paths if own.empty? # A configuration from outside the project, whose *.rb still counts.
        { "only" => @only, "omit" => @omit }.flat_map do |list, patterns|
          patterns.filter_map do |glob, pattern|
            next if own.any? { |path| pattern.match?(path) }

            directory = own.any? { |path| path.start_with?(File.join(dir, glob, "")) }
            next unless directory || list == "only"

            "filter.#{list} #{glob.inspect} stated in #{dir} matches no file#{". Write #{glob}/ for a directory" if directory}"
          end
        end
      end

      private

      def compile(glob)
        if (braces = glob.match(/\{([^{}]*,[^{}]*)\}/))
          return Regexp.union(braces[1].split(",", -1).map { |choice| compile("#{braces.pre_match}#{choice}#{braces.post_match}") })
        end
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
