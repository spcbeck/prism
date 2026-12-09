module Prism
  class Error < Exception
  end

  class ValidationError < Error
  end

  class BakeError < Error
  end

  class ShaderError < Error
  end
end
