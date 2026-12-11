require_relative "../lib/aot"

def feed(a, n)
  i = 0
  while i < n
    a.add(i)
    i += 1
  end
  a.add(0)
end
p feed(Acc.new, Integer(ARGV[0] || 10))
