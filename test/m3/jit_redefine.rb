# A def of the name after the calls: the next call runs the new def, under
# the JIT too (make test-jit, docs/jit.md)

def sq(x) = x * x

s = 0
2000.times { |i| s += sq(i) }
p s
def sq(x) = x + 1
p sq(3)

module Calc
  def self.twice(x) = x * 2
end
p Calc.twice(21)
module Calc
  def self.twice(x) = x * 3
end
p Calc.twice(21)
