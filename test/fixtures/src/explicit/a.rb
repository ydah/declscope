class A
  # declscope:private
  def exposed = 1 # want "declared private by"
  # declscope:ignore boundary
  private def hidden = 2
  # declscope:ignore boundary -- want "unused"
  private def other = 3
end
