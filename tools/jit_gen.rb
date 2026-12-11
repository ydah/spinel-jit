# jit_gen.rb -- the unit of make test-jit: the native variants of the
# methods of the profiles of a run of the tests (lib/fluxpinel/xpin/jit.rb).
#
# Usage: ruby tools/jit_gen.rb [--so SO BASE] [--iface KERNEL.rb KERNEL.c] OUT.rb SPINEL KERNEL_DIR MIN PROFILE...
#
# With --so, the unit has the class id base BASE and is compiled to the
# shared object SO (fxjitBASE.so), as `xpin jit compile` does. With
# --iface, the unit uses the classes of the kernel of a host build: the
# file of the kernel and its C (KernelIface).
# OUT.txt gets the methods that the unit leaves out, with the reason.
# FX_KIT_CFLAGS (the Makefile exports it) are the flags of the C compiler
# that checks the C of each method.

module Fluxpinel
  module Xpin
    class Failure < StandardError; end
  end
end
require_relative "../lib/fluxpinel/xpin/run"
require_relative "../lib/fluxpinel/xpin/profile"
require_relative "../lib/fluxpinel/xpin/jit"

so, base = ARGV.shift(3).drop(1) if ARGV[0] == "--so"
krb, kc = ARGV.shift(3).drop(1) if ARGV[0] == "--iface"
out, spinel, kernel, min, *profiles = ARGV
abort "usage: ruby tools/jit_gen.rb OUT.rb SPINEL KERNEL_DIR MIN PROFILE..." if profiles.empty?
iface = nil
if krb
  iface = Fluxpinel::Xpin::KernelIface.write(spinel: spinel, rb: krb, c: kc, dir: File.dirname(out))
  abort "jit_gen: no interface of the kernel: #{iface}" unless File.file?(iface)
end
all = profiles.reduce({ "methods" => [] }) { |a, f| Fluxpinel::Xpin::Profile.merge(a, Fluxpinel::Xpin::Profile.read(f)) }
jit = Fluxpinel::Xpin::Jit.new(spinel: spinel, kernel: kernel, overflow: "promote", work: File.dirname(out),
                               cc: ENV.fetch("CC", "cc"), cflags: ENV.fetch("FX_KIT_CFLAGS"), iface: iface)
text, rows = jit.unit(all["methods"], min: Integer(min), base: Integer(base || 0))
if so && text
  why = jit.shared(text, so)
  abort "jit_gen: #{why}" if why
end
File.write(out, text || "require_relative #{File.join(File.expand_path(kernel), 'fluxpinel').inspect}\nmodule FxJit\n  def self.jit_table = \"\"\nend\n")
File.write(out.sub(/\.rb\z/, ".txt"),
           jit.left_out.map { |m, why| "#{m['file']}:#{m['line']} #{m['name']}: #{why}\n" }.join)
puts "jit_gen: #{rows || 0} variants of #{all['methods'].size - jit.left_out.size} methods; " \
     "#{jit.left_out.size} methods left out (#{out.sub(/\.rb\z/, '.txt')})"
