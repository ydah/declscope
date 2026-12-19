class Item
  def run = compute(2)
  private
  def compute(x) = x + 1 # want "compute.*helper"
end
