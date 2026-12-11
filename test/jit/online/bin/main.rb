# fib until the JIT of layer 3 gives it a variant, or 60 s
def fib(n) = n < 2 ? n : fib(n - 1) + fib(n - 2)

start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
loop do
  t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  fib(20)
  break if Process.clock_gettime(Process::CLOCK_MONOTONIC) - t < 0.002
  break if t - start > 60
end
p fib(20)
