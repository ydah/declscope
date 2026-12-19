# frozen_string_literal: true

require "digest/sha2"

module SkillEmbed
  Skill = Data.define(:name, :description, :files, :digest)

  class SkillSet
    JUNK = %w[.DS_Store Thumbs.db desktop.ini .localized].freeze

    def self.from_dir(root)
      dirs = if File.file?(File.join(root, "SKILL.md"))
               [File.expand_path(root)]
             else
               Dir.children(root).map { |name| File.join(root, name) }
                 .select { |dir| !File.symlink?(dir) && File.file?(File.join(dir, "SKILL.md")) }
             end
      raise ArgumentError, "no SKILL.md under #{root}" if dirs.empty?

      names = {}
      dirs.map do |dir|
        files = {}
        digest = digest_dir(dir, embedded: true) { |path, data, _| files[path] = data.freeze }
        fields = Manifest.new(files.fetch("SKILL.md")).fields
        name = fields.fetch("name", File.basename(dir)).force_encoding(Encoding::UTF_8)
        if !name.valid_encoding? || name.empty? || name.start_with?(".") || name.match?(%r{[/\\:\x00-\x1f]})
          raise ArgumentError, "invalid skill name #{name.inspect}"
        end
        raise ArgumentError, "duplicate skill name #{name}" if names[name.downcase]

        names[name.downcase] = Skill.new(name, fields["description"], files.freeze, digest)
      end.sort_by(&:name).to_h { |skill| [skill.name, skill] }.freeze
    end

    def self.digest_dir(dir, embedded: false, &block)
      hash = Digest::SHA256.new
      walk(dir, "") do |path, full, stat|
        if JUNK.include?(File.basename(path))
          raise ArgumentError, "system file in skill: #{path}" if embedded
          next
        end
        raise ArgumentError, "not a regular file: #{path}" unless stat.file?

        data = File.binread(full)
        block&.call(path, data, stat)
        data = Manifest.new(data).normalize if path == "SKILL.md"
        hash << path.b << "\0#{data.bytesize}\0" << data
      end
      "sha256:#{hash.hexdigest}"
    end

    def self.walk(root, prefix, &block)
      Dir.children(File.join(root, prefix)).sort_by(&:b).each do |name|
        path = prefix + name
        full = File.join(root, path)
        stat = File.lstat(full)
        stat.directory? ? walk(root, "#{path}/", &block) : yield(path, full, stat)
      end
    end
    private_class_method :walk
  end
end
