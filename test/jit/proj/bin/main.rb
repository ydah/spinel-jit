require_relative "../lib/score"
require_relative "../lib/refused"
n = ARGV[0].to_i
t = 0.0
n.times { |i| t += Score.score(i, 0.5) + Refused.go(i) }
puts t
