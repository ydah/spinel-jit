# fluxpinel.rb -- the calls of an AOT program into Fluxpinel (docs/design.md,
# section 5).
#
# The program that spinel compiles as the kernel of the host build does
# require_relative of this file. Each function is a C function of Fluxpinel in
# the same TU (src/host.c), and a value crosses as it is (:any).
#
# - Fluxpinel.load(path) runs a Ruby file at the top level and answers the value
#   of its last statement. Each call runs the file again.
# - Fluxpinel.eval(src) does the same for a String.
# - Fluxpinel.call(obj, name, args) calls the method name of a value of Fluxpinel
#   with the Array args. The poly dispatch of AOT code does not know the
#   classes of Fluxpinel, so AOT code calls their methods through this.
# - Fluxpinel.session answers a new console session (src/console.c).
# - Fluxpinel.feed(session, line) adds a line to the session, and evaluates
#   the piece when it is complete. It answers the reply and the next prompt:
#   "=> value\nfx> ", "fx* " for more lines, or the exception. A local of a
#   piece stays for the next pieces, and `_` holds the last value. An exit
#   in a piece closes the session, and feed answers nil from then on.
#
# Call them from an entry: Fluxpinel starts after the top level of the kernel.
# Under CRuby, fluxpinel_cruby.rb gives the same functions.

module Fluxpinel
  native_func :load, [:string], :any, "fx_api_load"
  native_func :eval, [:string], :any, "fx_api_eval"
  native_func :call, [:any, :string, :any], :any, "fx_api_call"
  native_func :session, [], :any, "fx_api_session"
  native_func :feed, [:any, :string], :string, "fx_api_feed"
  # the JIT (src/jit.c): whether a variant of FxJit stands for the method
  # of its row, a call of that method by the interpreter, and what a
  # variant asks of the interpreter: a method of self that is not in the
  # unit, and an ivar of self
  native_func :jit_ok, [:int], :int, "fx_api_jit_ok"
  native_func :jit_call, [:int, :any, :any, :int, :any, :int], :any, "fx_api_jit_call"
  native_func :jit_self, [:any, :string, :any, :int, :int], :any, "fx_api_jit_self"
  native_func :jit_send, [:any, :string, :any, :int], :any, "fx_api_jit_send"
  native_func :jit_at, [:int], :int, "fx_api_jit_at"
  native_func :jit_ivar, [:any, :string], :any, "fx_api_jit_ivar"
  native_func :jit_ivar_set, [:any, :string, :any], :any, "fx_api_jit_ivar_set"
end
