# jit.rb -- the checks of the JIT (docs/jit.md) that a comparison with
# CRuby does not make: the kinds of the profile (src/jit.c) and the
# commands xpin profile and xpin promote.
#
# Usage: ruby test/jit.rb BUILD_DIR

require "json"
require "open3"
require "tmpdir"
require "fileutils"

bin = File.expand_path(ARGV[0] || "build")
FX = File.join(bin, "fluxpinel")
XPIN = File.join(bin, "xpin")
HERE = File.join(__dir__, "jit")
$failed = 0
$count = 0

def check(name, ok, why = nil)
  $count += 1
  puts "#{ok ? 'ok' : 'NG'} #{name}"
  return if ok
  $failed += 1
  puts "   #{why}" if why
end

def profile_of(script, dir)
  out = File.join(dir, "profile.json")
  _, err, st = Open3.capture3({ "FLUXPINEL_PROFILE" => out }, FX, script)
  raise "#{script}: #{err}" unless st.success?
  JSON.parse(File.read(out))["methods"].to_h { |m| [m["name"], m] }
end

Dir.mktmpdir do |tmp|
  # the kind of each value (src/jit.c, fx_jit_type)
  ms = profile_of(File.join(HERE, "kinds.rb"), tmp)
  {
    "k_nil" => [["nil"]], "k_bool" => [["bool"]], "k_int" => [["Integer"]], "k_big" => [["(bignum)"]],
    "k_flt" => [["Float"]], "k_str" => [["String"]], "k_sym" => [["Symbol"]], "k_ary" => [["Array[untyped]"]],
    "k_hash" => [["Hash[untyped, untyped]"]], "k_range" => [["(range)"]], "k_proc" => [["(proc)"]],
    "k_class" => [["(class)"]], "k_obj" => [["(object)"]], "two" => [%w[Integer Float], %w[String nil]],
  }.each do |name, rows|
    got = ms.dig(name, "rows")&.map { |r| r["args"] }
    check("kind #{name}", got == rows, "rows #{got.inspect}, want #{rows.inspect}")
  end
  check("return kind", ms.dig("two", "rows", 0, "ret") == "Integer", ms["two"].inspect)
  check("counts", ms.dig("k_bool", "calls") == 2 && ms.dig("two", "rows", 0, "count") == 3, ms["two"].inspect)
  check("singleton of a class", ms["s"]&.values_at("owner", "singleton", "module") == ["Foo", true, false], ms["s"].inspect)
  check("singleton of a module", ms["m"]&.values_at("owner", "singleton", "module") == ["Mo", true, true], ms["m"].inspect)
  check("file and line", ms.dig("k_int", "line") == 3 && ms.dig("k_int", "file") == File.realpath(File.join(HERE, "kinds.rb")))
  check("varied", ms.dig("many", "varied") == true && ms.dig("many", "rows").size == 8, ms["many"].inspect)
  # the calls of threads add up: the walker lock orders them
  check("threads", ms.dig("t", "calls") == 4000, ms["t"].inspect)

  # no FLUXPINEL_PROFILE: no file
  out, = Open3.capture3(FX, File.join(HERE, "kinds.rb"))
  check("no profile", out.empty? && Dir.glob(File.join(tmp, "*")) == [File.join(tmp, "profile.json")])

  # xpin profile adds a run to the last ones; xpin promote proposes
  proj = File.join(tmp, "proj")
  FileUtils.cp_r(File.join(HERE, "proj"), proj)
  2.times { Open3.capture3(XPIN, "profile", "--", "300", chdir: proj) }
  prof = JSON.parse(File.read(File.join(proj, ".fluxpinel/profile.json")))["methods"].to_h { |m| [m["name"], m] }
  check("xpin profile adds the runs", prof.dig("score", "calls") == 600, prof["score"].inspect)
  out, err, st = Open3.capture3(XPIN, "promote", "--min", "100", chdir: proj)
  check("xpin promote", st.success? && out.include?("aot: lib/score.rb") &&
        out.include?("def self.score: (Integer, Float) -> Float") &&
        out.include?("require_relative \"score\""), "#{out}#{err}")
  check("xpin promote leaves out a file that spinel refuses", out.include?("skip lib/refused.rb"), out)
  check("xpin promote writes nothing", !File.exist?(File.join(proj, "sig")))
  _, _, st = Open3.capture3(XPIN, "promote", "--min", "100", "--write", chdir: proj)
  check("xpin promote --write", st.success? && File.read(File.join(proj, "sig/score.rbs")).include?("def self.score"))

  # jit = "static": xpin build puts the variants of the hot methods of the
  # profile in the binary, and the binary runs them
  fib = File.join(tmp, "fib")
  FileUtils.cp_r(File.join(HERE, "fib"), fib)
  out, err, st = Open3.capture3({ "FLUXPINEL_JIT" => "force" }, XPIN, "profile", "--", "15", chdir: fib)
  check("xpin profile of fib", st.success? && out == "610\n27.5\n", "#{out}#{err}")
  out, err, st = Open3.capture3({ "FLUXPINEL_JIT" => "force" }, XPIN, "build", chdir: fib)
  check("xpin build with jit = static", st.success? && err.include?("the unit has 2 native variants"), "#{out}#{err}")
  binary = File.join(fib, "build/xpin/fluxpinel")
  out, err, st = Open3.capture3({ "FLUXPINEL_JIT" => "force" }, binary, "bin/main.rb", "25", chdir: fib)
  check("the variants run", st.success? && out == "75025\n27.5\n" && err.include?("jit: 3 calls ran a native variant"),
        "#{out}#{err}")
  out, err, st = Open3.capture3({ "FLUXPINEL_JIT" => "off" }, binary, "bin/main.rb", "25", chdir: fib)
  check("FLUXPINEL_JIT=off runs no variant", st.success? && out == "75025\n27.5\n" && !err.include?("jit:"), "#{out}#{err}")
  out, _, st = Open3.capture3(XPIN, "run", "--", "25", chdir: fib)
  check("xpin run runs the binary", st.success? && out == "75025\n27.5\n", out)
  # the proposal of xpin promote, with rbs = "sig", makes a build
  aot = File.join(tmp, "aot")
  FileUtils.cp_r(File.join(HERE, "proj"), aot)
  File.write(File.join(aot, "lib/aot.rb"), "module App\n  def self.hi = 1\nend\n")
  File.write(File.join(aot, "spin.toml"), "#{File.read(File.join(aot, 'spin.toml'))}\n[fluxpinel]\naot = \"lib/aot.rb\"\n" \
             "on_stale = \"interpret\"\nnotice = \"off\"\n")
  Open3.capture3(XPIN, "profile", "--", "2000", chdir: aot)
  out, err, st = Open3.capture3(XPIN, "promote", "--write", chdir: aot)
  check("xpin promote --write with aot", st.success? && File.read(File.join(aot, "lib/aot.rb")).include?("require_relative \"score\"") &&
        out.include?("needs rbs = \"sig\""), "#{out}#{err}")
  File.write(File.join(aot, "spin.toml"), "#{File.read(File.join(aot, 'spin.toml'))}rbs = \"sig\"\n")
  out, err, st = Open3.capture3(XPIN, "build", chdir: aot)
  log = File.read(File.join(aot, "build/xpin/build.log"))
  check("xpin build of the proposal", st.success? && log.include?("--rbs #{File.realpath(aot)}/sig") &&
        File.read(File.join(aot, "build/xpin/work/kernel.c")).include?("Score_s_score"), "#{out}#{err}")
  out, = Open3.capture3(File.join(aot, "build/xpin/fluxpinel"), "bin/main.rb", "2000", chdir: aot)
  check("the binary of the proposal", out == "4997500.0\n", out)
end

puts "#{$count - $failed}/#{$count} passed"
exit($failed.zero? ? 0 : 1)
