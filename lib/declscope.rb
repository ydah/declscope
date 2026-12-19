# frozen_string_literal: true

require_relative "declscope/version"

module Declscope
  class Error < StandardError; end
end

require_relative "declscope/project"
require_relative "declscope/index"
require_relative "declscope/analysis"
