# A break out of a block that loop yields to: with the JIT, the def is a
# native variant, and the break of the block of the interpreter goes
# through the StopIteration handler of the native loop.
class Count
  include Enumerable

  def each
    i = 0
    loop { yield(i += 1) }
  end
end

def ups
  i = 0
  loop { yield(i += 1) }
end

def ups_next(e)
  loop { yield(e.next) }
end

p Count.new.each { |x| break x * 10 if x > 3 }
p ups { |x| break x if x > 2 }
p Count.new.first(3), Count.new.lazy.map { |x| x * 2 }.take_while { |x| x < 9 }.to_a
p ups_next([1, 2, 3].each) { |x| break :big if x > 1 }
p ups_next([1, 2].each) { |x| x }
r = []
p(ups { |x| next if x.odd?; r << x; break r if r.size == 3 })
