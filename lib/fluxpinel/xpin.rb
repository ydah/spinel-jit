# xpin.rb -- the subcommands of xpin that are Ruby programs.
#
# src/xpin.c gives the interpreter the command line
#
#   xpin.rb PROG KIT_CONF NAME ARG...
#
# for such a subcommand. PROG is the name of the command (xpin or
# fluxpinel), for the messages. KIT_CONF is the file of the build kit
# (xpin/kit.rb). NAME is the subcommand.

require_relative "xpin/kit"
require_relative "xpin/settings"
require_relative "xpin/flags"
require_relative "xpin/record"
require_relative "xpin/state"
require_relative "xpin/fills"
require_relative "xpin/build"
require_relative "xpin/compile"
require_relative "xpin/run"
require_relative "xpin/status"
require_relative "xpin/check"
require_relative "xpin/console"
require_relative "xpin/spin"
require_relative "xpin/profile"
require_relative "xpin/promote"
require_relative "xpin/jit"
require_relative "xpin/jit_cache"

module Fluxpinel
  module Xpin
    # A failure that the user can repair: the message goes to stderr with
    # the name of the command, and the status is 1.
    class Failure < StandardError; end

    def self.main(argv)
      prog, kit_conf, name, *args = argv
      case name
      when "build" then Build.new(prog, Kit.read(kit_conf), Dir.pwd).run(args)
      when "compile" then return Compile.new(prog, Kit.read(kit_conf), Dir.pwd).run(args)
      when "run" then Run.new(prog, Kit.read(kit_conf), Dir.pwd).run(args)
      when "profile" then Profile.new(prog, Kit.read(kit_conf), Dir.pwd).run(args)
      when "promote" then return Promote.new(prog, Kit.read(kit_conf), Dir.pwd).run(args)
      when "jit" then return JitCache.new(prog, Kit.read(kit_conf), Dir.pwd).run(args)
      when "jitd" then return JitCache.new(prog, Kit.read(kit_conf), Dir.pwd).daemon(args)
      when "status" then return Status.new(prog, Kit.read(kit_conf), Dir.pwd).run(args)
      when "check" then return Check.new(prog, Kit.read(kit_conf), Dir.pwd).run(args)
      when "console" then Console.new(prog, Kit.read(kit_conf), Dir.pwd).run(args)
      when "init" then return Spin.new(prog, Kit.read(kit_conf), Dir.pwd).init(args)
      when "add" then return Spin.new(prog, Kit.read(kit_conf), Dir.pwd).add(args)
      else raise Failure, "the command #{name} is not available yet"
      end
      0
    rescue Failure => e
      warn "#{prog}: #{e.message}"
      1
    end
  end
end

exit Fluxpinel::Xpin.main(ARGV)
