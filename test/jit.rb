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
  # layer 2 and 3 (jit = "offline" and "online"): a kit with the units of
  # spinel only
  if File.read(File.join(bin, "kit.conf")).include?("\nunits=1\n")
    cache = File.join(tmp, "cache")
    env = { "FLUXPINEL_JIT_CACHE" => cache }
    off = File.join(tmp, "offline")
    FileUtils.cp_r(File.join(HERE, "fib"), off)
    File.write(File.join(off, "spin.toml"), File.read(File.join(off, "spin.toml")).sub('"static"', '"offline"'))
    Open3.capture3(env, XPIN, "profile", "--", "15", chdir: off)
    out, err, st = Open3.capture3(env.merge("FLUXPINEL_JIT" => "force"), XPIN, "build", chdir: off)
    sos = Dir.glob(File.join(cache, "*", "fxjit*.so"))
    check("xpin build with jit = offline compiles to the cache", st.success? && sos.size == 1 &&
          err.include?("jit: 2 native variants in #{File.dirname(sos[0])}"), "#{out}#{err}")
    check("the directory of the cache is the user's alone", sos.size == 1 && (File.stat(File.dirname(sos[0])).mode & 0o777) == 0o700)
    binary = File.join(off, "build/xpin/fluxpinel")
    out, err, st = Open3.capture3(env.merge("FLUXPINEL_JIT" => "force"), binary, "bin/main.rb", "25", chdir: off)
    check("the binary loads the unit and runs its variants", st.success? && out == "75025\n27.5\n" &&
          err.include?("jit: 3 calls ran a native variant (1 units)"), "#{out}#{err}")
    out, err, st = Open3.capture3(env.merge("FLUXPINEL_JIT" => "off"), binary, "bin/main.rb", "25", chdir: off)
    check("FLUXPINEL_JIT=off loads no unit", st.success? && out == "75025\n27.5\n" && !err.include?("jit:"), "#{out}#{err}")
    unless sos.empty?
      File.chmod(0o777, sos[0])
      out, err, = Open3.capture3(env.merge("FLUXPINEL_JIT" => "force"), binary, "bin/main.rb", "25", chdir: off)
      check("a unit that others can write does not load", err.include?("jit: 0 calls ran a native variant (0 units)"), "#{out}#{err}")
      File.chmod(0o755, sos[0])
    end
    # the classes of the kernel (aot) in a unit, with the interface of the kernel
    if File.read(File.join(bin, "kit.conf")).include?("\niface=1\n")
      kobj = File.join(tmp, "kobj")
      kenv = { "FLUXPINEL_JIT_CACHE" => File.join(tmp, "kcache"), "FLUXPINEL_JIT" => "force" }
      FileUtils.cp_r(File.join(HERE, "kobj"), kobj)
      # the profile of the binary: the kind of the argument is the class of the kernel
      Open3.capture3(kenv, XPIN, "build", chdir: kobj)
      Open3.capture3(kenv, XPIN, "profile", "--", "10", chdir: kobj)
      out, err, st = Open3.capture3(kenv, XPIN, "jit", "compile", "--min", "1", chdir: kobj)
      unit = Dir.glob(File.join(kobj, "build/xpin/jit/fxjit*.rb")).map { |f| File.read(f) }.join
      check("a unit calls a class of the kernel in C", st.success? && err.include?("jit: 1 native variants") &&
            unit.include?("a.add(i)") && unit.include?("(untyped, Acc, Integer)"), "#{out}#{err}#{unit}")
      out, err, st = Open3.capture3(kenv, File.join(kobj, "build/xpin/fluxpinel"),
                                    "bin/main.rb", "100", chdir: kobj)
      check("the variant takes an object of the kernel", st.success? && out == "4950\n" &&
            err.include?("jit: 1 calls ran a native variant (1 units)"), "#{out}#{err}")
    end
    out, err, st = Open3.capture3(env, XPIN, "jit", "compile", "--min", "100000", chdir: off)
    check("xpin jit compile with no hot method", st.success? && err.include?("jit: no method of the profile goes in") &&
          Dir.glob(File.join(cache, "*", "fxjit*.so")).size == 1, "#{out}#{err}")
    out, err, st = Open3.capture3(env, XPIN, "jit", "compile", "--min", "1", chdir: off)
    now = Dir.glob(File.join(cache, "*", "fxjit*.so"))
    check("xpin jit compile writes a new unit in place of the last", st.success? && now.size == 1 && now != sos, "#{out}#{err}")
    out, err, st = Open3.capture3(env, XPIN, "jit", "clear", chdir: off)
    check("xpin jit clear", st.success? && Dir.glob(File.join(cache, "*", "fxjit*.so")).empty?, "#{out}#{err}")
    # jitd takes the profile of a run (FLUXPINEL_PROFILE=.fluxpinel/runs/%p.json)
    runs = File.join(off, ".fluxpinel/runs")
    FileUtils.mkdir_p(runs)
    Open3.capture3(env.merge("FLUXPINEL_PROFILE" => File.join(runs, "%p.json")), binary, "bin/main.rb", "12", chdir: off)
    out, err, st = Open3.capture3(env.merge("FLUXPINEL_JIT" => "force"), XPIN, "jitd", "--once", chdir: off)
    check("xpin jitd takes the profiles of the runs", st.success? && Dir.glob(File.join(runs, "*")).empty? &&
          Dir.glob(File.join(cache, "*", "fxjit*.so")).size == 1, "#{out}#{err}")
    # the profile of a package (B7): xpin add compiles its methods
    FileUtils.cp_r(File.join(HERE, "pkg"), File.join(tmp, "pkg"))
    File.write(File.join(off, "bin/twice.rb"), "require \"twice\"\np Twice.twice(21)\n")
    out, err, st = Open3.capture3(env, XPIN, "add", "twice", "--path", "../pkg/twice", chdir: off)
    check("xpin add compiles the profile of the package", st.success? && err.include?("jit: "), "#{out}#{err}")
    out, err, st = Open3.capture3(env.merge("FLUXPINEL_JIT" => "force"), binary, "-I", File.join(tmp, "pkg/twice"),
                                  "bin/twice.rb", chdir: off)
    check("the first run after xpin add runs the variant of the package", st.success? && out == "42\n" &&
          err.include?("jit: 1 calls ran a native variant"), "#{out}#{err}")

    # layer 3: the binary compiles fib while it runs
    on = File.join(tmp, "online")
    FileUtils.cp_r(File.join(HERE, "online"), on)
    out, err, st = Open3.capture3(env, XPIN, "build", chdir: on)
    check("xpin build with jit = online", st.success?, "#{out}#{err}")
    binary = File.join(on, "build/xpin/fluxpinel")
    out, err, st = Open3.capture3(env.merge("FLUXPINEL_JIT" => "force", "FLUXPINEL_JIT_HOT" => "100"), binary, "bin/main.rb", chdir: on)
    check("a hot def gets a variant while the program runs", st.success? && out == "6765\n" && err =~ /jit: [1-9]\d* calls ran a native variant \(1 units\)/,
          "#{out}#{err}")
    out, err, st = Open3.capture3(env.merge("FLUXPINEL_JIT" => "force", "FLUXPINEL_JIT_HOT" => "100",
                                            "FLUXPINEL_JIT_UNITS" => "2"), binary, "bin/redefine.rb", "4", chdir: on)
    check("the units that load stay at the bound", st.success? && out == "11\n22\n33\n" && err =~ /\((1|2) units\)/, "#{out}#{err}")
    out, err, st = Open3.capture3(env.merge("FLUXPINEL_JIT" => "force", "FLUXPINEL_JIT_HOT" => "100", "PATH" => "/nonexistent",
                                            "FLUXPINEL_JIT_CACHE" => File.join(tmp, "cache2")), binary, "bin/redefine.rb", "2", chdir: on)
    check("with no C compiler, the binary tells it once and goes on", st.success? && out == "11\n22\n33\n" &&
          err.scan("no C compiler").size == 1, "#{out}#{err}")
  end

end

puts "#{$count - $failed}/#{$count} passed"
exit($failed.zero? ? 0 : 1)
