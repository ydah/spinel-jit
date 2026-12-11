# Defs that a variant of the JIT takes with self: instance methods, ivars,
# calls of methods out of the unit, yield, and Array and Hash arguments

class Counter
  def initialize = @n = 0
  def add(k) = @n += k
  def total = @n
  def twice_add(k)
    add(k)
    add(k)
    @n
  end
  def scaled(k) = total * k
end

c = Counter.new
5.times { |i| c.add(i) }
p c.total, c.twice_add(3), c.scaled(2)

# a subclass with its own method of a name that the base calls
class Doubler < Counter
  def total = super * 2
end
d = Doubler.new
d.add(4)
p d.scaled(3)

def each_twice(x)
  yield x
  yield x * 2
end
each_twice(5) { |v| p v }
p(block_given? ? 1 : 0)

def given? = block_given?
p given?, given? {}

def find_first(a, x)
  a.each_with_index { |v, i| return i if v == x }
  nil
end
p find_first([3, 4, 5], 5), find_first([1, 2], 9)

def total_of(a) = a.sum
p total_of([1, 2, 3]), total_of([1.5, 2])

def push_twice(a, v)
  a << v
  a << v
  a.size
end
arr = [1]
p push_twice(arr, 2), arr

def lookup(h, k) = h[k] || :none
p lookup({ a: 1 }, :a), lookup({ "x" => 2 }, "y")

def add_key(h, k)
  h[k] = k.to_s * 2
  h.size
end
h = {}
p add_key(h, :ab), h

def helper(x) = x + 100
def uses_helper(x) = helper(x) * 2
p uses_helper(1)

# a break out of the block of a variant that yields
def each_up(n)
  i = 0
  while i < n
    yield i
    i += 1
  end
  :done
end
p(each_up(10) { |i| break i * 10 if i == 3 })
p each_up(2) { |i| i }
