# One name defined again, with another body each time, and each def hot
# for some seconds: the count of the units that load stays at the bound
# (FLUXPINEL_JIT_UNITS)
SECONDS = Float(ARGV[0] || 5)
%w[1 2 3].each do |k|
  file = File.join(__dir__, "step.rb")
  File.write(file, "def step(j) = j * #{k} + #{k}\n")
  load file
  t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  i = 0
  while Process.clock_gettime(Process::CLOCK_MONOTONIC) - t < SECONDS
    step(i % 1000)
    i += 1
  end
  p step(10)
end
