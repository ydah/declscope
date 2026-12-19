module Authentication
  private

  def normalize(value) # want "method Authentication#normalize is private to namespace"
    value.strip
  end
end
