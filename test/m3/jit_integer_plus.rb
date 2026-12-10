# A def in a builtin class takes back each native variant: spinel compiled
# the operators of the variant as C

def add(a, b) = a + b
def fadd(a, b) = a + b

p add(1, 2), fadd(1.5, 2.0)

class Integer
  def +(other) = 42
end

p add(1, 2), fadd(1.5, 2.0)
