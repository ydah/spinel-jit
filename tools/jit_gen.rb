# jit_gen.rb -- the unit of make test-jit: the native variants of the
# methods of the profiles of a run of the tests (lib/fluxpinel/xpin/jit.rb).
#
# Usage: ruby tools/jit_gen.rb OUT.rb SPINEL KERNEL_DIR MIN PROFILE...
#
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

out, spinel, kernel, min, *profiles = ARGV
abort "usage: ruby tools/jit_gen.rb OUT.rb SPINEL KERNEL_DIR MIN PROFILE..." if profiles.empty?
all = profiles.reduce({ "methods" => [] }) { |a, f| Fluxpinel::Xpin::Profile.merge(a, Fluxpinel::Xpin::Profile.read(f)) }
jit = Fluxpinel::Xpin::Jit.new(spinel: spinel, kernel: kernel, overflow: "promote", work: File.dirname(out),
                               cc: ENV.fetch("CC", "cc"), cflags: ENV.fetch("FX_KIT_CFLAGS"))
text, rows = jit.unit(all["methods"], min: Integer(min))
File.write(out, text || "require_relative #{File.join(File.expand_path(kernel), 'fluxpinel').inspect}\nmodule FxJit\n  def self.jit_table = \"\"\nend\n")
File.write(out.sub(/\.rb\z/, ".txt"),
           jit.left_out.map { |m, why| "#{m['file']}:#{m['line']} #{m['name']}: #{why}\n" }.join)
puts "jit_gen: #{rows || 0} variants of #{all['methods'].size - jit.left_out.size} methods; " \
     "#{jit.left_out.size} methods left out (#{out.sub(/\.rb\z/, '.txt')})"
