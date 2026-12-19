class User < Base
  include Authentication
  include Billing

  def initialize(email)
    @email = email # want "ivar User#@email"
  end

  def save
    persist # inherited
  end
end
