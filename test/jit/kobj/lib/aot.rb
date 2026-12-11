# A class of the kernel, which the native variant of feed calls in C
class Acc
  attr_reader :n

  def initialize = @n = 0
  def add(k) = @n += k
end
