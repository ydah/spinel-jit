# A def of a method that a hot method calls: the caller runs the new def
# from its next call on, and from the next round of a loop that is running

def step(i) = i + 1

def total(n)
  s = 0
  i = 0
  while i < n
    s += step(i)
    i += 1
  end
  s
end

p total(100)
def step(i) = i * 10
p total(100)

# the loop calls the interpreter through a block, which defines step again
# in its fifth round
def rounds(n)
  s = 0
  n.times do |i|
    def step(i) = -i if i == 5
    s += step(i)
  end
  s
end
p rounds(10)
