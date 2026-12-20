# declscope:shared(descendants)
class Base
  private
  def called = 1
  def local = 2 # want "surplus"
end
class Another
  private
  # declscope:private -- want "unused"
  def helper = 0
end
