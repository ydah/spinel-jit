# jit_online.rb -- the compile of layer 3 of the JIT (docs/jit.md): a
# binary with jit = "online" runs it in a child process when a method of
# the program gets hot, and loads the shared object that it writes.
#
# Usage: fluxpinel jit_online.rb KIT_CONF PROFILE MIN BASE DIR
#
# It compiles the methods of PROFILE with MIN calls or more to the unit
# fxjitBASE.so in DIR, the cache of the binary, and removes the other
# units of DIR: the new one has each hot method (the compaction of the
# design). The status is 0 when the unit is there, 3 when there is no C
# compiler, and 1 when no unit came out.

module Fluxpinel
  module Xpin
    class Failure < StandardError; end
  end
end
require "fileutils"
require "shellwords"
require_relative "kit"
require_relative "run"
require_relative "profile"
require_relative "jit"
require_relative "jit_cache"

conf, profile, min, base, dir = ARGV
abort "usage: jit_online.rb KIT_CONF PROFILE MIN BASE DIR" unless dir
kit = Fluxpinel::Xpin::Kit.read(conf)
exit 3 unless system("command -v #{kit.cc.shellescape} > /dev/null 2>&1")
work = File.join(dir, "work#{base}")
FileUtils.mkdir_p(work)
begin
  jit = Fluxpinel::Xpin::Jit.new(spinel: kit.spinel, kernel: kit.kernel, overflow: kit.overflow, work: work,
                                 cc: [*(kit.cpath.empty? ? [] : ["CPATH=#{kit.cpath.shellescape}"]), kit.cc].join(" "),
                                 cflags: kit.cflags, iface: Fluxpinel::Xpin::JitCache.iface_of(dir))
  text, = jit.unit(Fluxpinel::Xpin::Profile.read(profile)["methods"], min: Integer(min), base: Integer(base))
  exit 1 unless text
  so = File.join(work, "fxjit#{base}.so")
  why = jit.shared(text, so)
  if why
    warn why
    exit 1
  end
  File.chmod(0o755, so)
  others = Dir.glob(File.join(dir, "fxjit*.so"))
  File.rename(so, File.join(dir, File.basename(so)))
  others.each { |f| File.delete(f) }
ensure
  FileUtils.rm_rf(work)
  File.delete(profile) if File.exist?(profile)
end
