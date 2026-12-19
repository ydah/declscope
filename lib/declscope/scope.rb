# frozen_string_literal: true

module Declscope
  class Scope
    include Comparable

    attr_reader :rank, :spelling

    def initialize(rank, spelling)
      @rank = rank
      @spelling = spelling
      freeze
    end

    PRIVATE = new(0, "private")
    SHARED_TEST = new(1, "shared(test)")
    SHARED = new(2, "shared")
    ALL = [PRIVATE, SHARED_TEST, SHARED].freeze

    def <=>(other) = rank <=> other.rank

    def admits?(from_test:, same_namespace:)
      same_namespace || self == SHARED || (self == SHARED_TEST && from_test)
    end

    def self.narrowest(uses)
      ALL.find { |scope| uses.all? { |use| scope.admits?(**use) } }
    end

    def to_s = spelling
  end
end
