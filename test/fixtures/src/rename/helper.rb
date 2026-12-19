class Item
  def run = compute(2)
  private
  def compute(x) = x + 1 # want "compute.*helper"
end

class Config
  LIMIT = 4 # want "LIMIT.*helper"
  private_constant :LIMIT

  def initialize
    @value = LIMIT # want "@value.*helper"
  end

  def read = @value
end
