# fib(25) again and again: the time of each round shows when the JIT of
# layer 3 gives fib a native variant
def fib(n) = n < 2 ? n : fib(n - 1) + fib(n - 2)

rounds = Integer(ARGV[0] || 40)
times = []
rounds.times do
  t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  fib(25)
  times << Process.clock_gettime(Process::CLOCK_MONOTONIC) - t
end
puts times.map { |t| format("%.1f", t * 1000) }.join(" ")
