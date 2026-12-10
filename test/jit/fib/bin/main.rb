def fib(n) = n < 2 ? n : fib(n - 1) + fib(n - 2)
def half(x) = x / 2.0
p fib(Integer(ARGV[0] || 20)), half(fib(10))
