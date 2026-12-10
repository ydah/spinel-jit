# jit.rb -- the checks of the JIT (docs/jit.md) that a comparison with
# CRuby does not make: the kinds of the profile (src/jit.c).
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

end

puts "#{$count - $failed}/#{$count} passed"
exit($failed.zero? ? 0 : 1)
