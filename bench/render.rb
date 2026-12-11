# Pages rendered by THREADS threads at once: each page is a row of cells
# that a def joins into a String. A walked def holds the walker lock, so
# the threads take turns; a native variant runs with no walker lock.
#
# Usage: fluxpinel bench/render.rb THREADS PAGES

def cell(i, j) = "<td>#{i * j % 97}</td>"

def row(i, n)
  s = +"<tr>"
  j = 0
  while j < n
    s << cell(i, j)
    j += 1
  end
  s << "</tr>"
end

def page(k, rows)
  out = +""
  i = 0
  while i < rows
    out << row(i + k, 40)
    i += 1
  end
  out.size
end

threads = Integer(ARGV[0] || 1)
pages = Integer(ARGV[1] || 400)
t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
sizes = Array.new(threads) do |n|
  Thread.new { (0...pages / threads).sum { |k| page(k + n, 50) } }
end.map(&:value)
puts "#{threads} threads: #{sizes.sum} bytes in #{format('%.2f', Process.clock_gettime(Process::CLOCK_MONOTONIC) - t)} s"
