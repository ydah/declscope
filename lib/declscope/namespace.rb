# frozen_string_literal: true

module Declscope
  module Namespace
    module_function

    def normalize(name)
      name.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
          .gsub(/([a-z\d])([A-Z])/, '\1_\2')
          .gsub(/[^[:alnum:]]+/, "_").delete_prefix("_").delete_suffix("_").downcase
    end

    def from_path(path, test) = normalize(stem(path, test))

    # The name of a file, or of the file that a test is about.
    def stem(path, test)
      stem = File.basename(path, ".*")
      test ? stem.sub(/\Atest_|_(?:spec|test)\z/, "") : stem
    end

    def qualifies?(identifier, namespace, vocabulary = {})
      name = "_#{normalize(identifier)}"
      [namespace, *vocabulary[namespace]].any? do |candidate|
        word = "_#{normalize(candidate)}"
        name.include?(word) ||
          (word.end_with?("e") && name.include?("#{word.chop}ing")) ||
          (word.end_with?("y") && (name.include?("#{word.chop}ies") || name.include?("#{word.chop}ied")))
      end
    end
  end
end
