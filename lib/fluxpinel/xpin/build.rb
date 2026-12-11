# build.rb -- xpin build: the binary of the interpreter with the native
# part of the project.
#
# The steps are those of the host build of the Makefile of Fluxpinel
# (docs/design.md, section 3.6), with the files of the build kit:
#
#   1. spin finds the packages of the project and compiles their C code
#      (`spin flags`, flags.rb)
#   2. spinel compiles the file of `aot` to C, as a library (kernel.c)
#   3. the tools of the kit write the wrappers of the entries and the boxes
#      of the ivars (entries.c, ivars.c)
#   4. the C compiler makes one binary from Fluxpinel, the three files and
#      the C code of the packages
#
# A project with no `aot` has no steps 2 and 3: its binary is Fluxpinel
# with the C code of the packages.
#
# The output is in build/xpin of the project:
#
#   build/xpin/fluxpinel    the binary
#   build/xpin/build.log    the output of the commands of the last build
#   build/xpin/built        what the binary came from: the stamp of the kit,
#                           the settings, the line of `spin flags` and
#                           each source file
#   build/xpin/work/        the files of the steps

require "digest"
require "fileutils"
require "rbconfig"
require "shellwords"

module Fluxpinel
  module Xpin
    class Build
      OUT = "build/xpin"
      ALLOW = "--allow-native-build"
      FLAGS = "spin.flags"
      # `xpin run` starts a build with it; it is not for the user
      BACKGROUND = "--background"

      def initialize(prog, kit, root)
        @prog = prog
        @kit = kit
        @root = root
        @out = File.join(root, OUT)
        @work = File.join(@out, "work")
        @log = File.join(@out, "build.log")
      end

      def run(args)
        others = args - [ALLOW, BACKGROUND]
        raise Failure, "build takes #{ALLOW} and no other argument" unless others.empty?
        settings = Settings.read(File.join(@root, "spin.toml"))
        aot = settings.aot
        source = aot && File.expand_path(aot, @root)
        raise Failure, "#{settings.path}: aot names #{aot}, which is not a file" if aot && !File.file?(source)

        # a build in the background leaves the terminal of `xpin run`, so
        # an interrupt of the program does not stop it
        if args.include?(BACKGROUND)
          begin
            Process.setsid
          rescue SystemCallError
            nil
          end
        end
        last = Record.read(@root)
        say "the last build took #{seconds(last.seconds)}" if last && last.seconds > 0
        started = Time.now.to_f
        @state = State.new(@root)
        unless @state.claim(started)
          raise Failure, "a build of the project runs now (#{@prog} status shows it)"
        end
        ok = false
        begin
          make(settings, source, args.include?(ALLOW), started)
          ok = true
        ensure
          @state.release(ok)
          @state = nil
        end
      end

      # The flags of the project (flags.rb), from `spin flags`. It starts
      # the log of a build. `xpin run` calls it with no message, for a run
      # that can go on with no build.
      def packages(allow, quiet: false)
        FileUtils.mkdir_p(@work)
        File.write(@log, "")
        step("spin reads the packages", quiet: quiet) { spin_flags(allow) }
        Flags.new(File.read(File.join(@work, FLAGS)), threads?)
      end

      # The flags of the last call of `spin flags`, or nil when spin.toml
      # or spin.lock is newer than them.
      def packages_of_last
        file = File.join(@work, FLAGS)
        return nil unless File.file?(file)
        at = File.mtime(file)
        inputs = %w[spin.toml spin.lock].map { |f| File.join(@root, f) }.select { |f| File.file?(f) }
        return nil if inputs.any? { |f| File.mtime(f) > at }
        Flags.new(File.read(file), threads?)
      end

      private

      def make(settings, source, allow, started)
        aot = settings.aot
        start = now
        flags = packages(allow)
        jit = settings.jit == "static" ? jit_unit(settings, source) : nil
        if settings.shared_jit?
          raise Failure, "#{settings.path}: jit = \"#{settings.jit}\" needs a spinel with units (spinel --unit)" unless @kit.units?
          # the kernel is the root of the units of the cache: the functions
          # of Fluxpinel first, at class id 0 as the interface of the kernel
          # needs (KernelIface), then the file of aot
          root = File.join(@work, "root.rb")
          FileUtils.mkdir_p(@work)
          File.write(root, [File.join(@kit.kernel, "fluxpinel"), *source].map do |f|
            "require_relative #{Jit.relative(f, @work).inspect}\n"
          end.join)
          source = jit = root
        end
        if aot.nil? && jit.nil? && flags.links.empty?
          raise Failure, "#{settings.path}: [fluxpinel] has no aot and no package has C code, " \
                         "so the project has no native part"
        end
        sources = []
        kernel = nil
        if aot || jit
          kernel_c = File.join(@work, "kernel.c")
          what = [aot, settings.jit == "static" && "the native variants of #{Profile::FILE}"].select { |w| w }.join(" and ")
          what = "the root kernel of the JIT" if what.empty?
          step("spinel compiles #{what}") { spinel(jit || source, kernel_c, settings, flags) }
          kernel = File.read(kernel_c)
          File.write(File.join(@work, "kernel_defines.h"), defines_of(kernel))
          sources = sources_of(kernel)
        end
        File.write(File.join(@work, "sources.c"), sources_c(sources, flags))
        step("the C compiler makes the binary") do
          if kernel
            tool("entry_gen.rb", settings.main.to_s, File.join(@work, "kernel.h"), to: "entries.c")
            tool("ivar_gen.rb", kernel_c, to: "ivars.c")
          end
          link(kernel, settings.main, [flags.links.shelljoin, kernel ? links_of(kernel) : ""].reject(&:empty?).join(" "),
               online: settings.jit == "online")
          # the binary tells the methods of its kernel that its
          # interpreter runs (fills.rb), and runs no program
          fills = File.join(@work, Fills::FILE)
          sh("FLUXPINEL_FILLS=1 #{File.join(@work, 'fluxpinel').shellescape} < /dev/null > #{fills.shellescape}")
        end
        binary = File.join(@out, "fluxpinel")
        File.rename(File.join(@work, "fluxpinel"), binary)
        File.rename(File.join(@work, Fills::FILE), File.join(@out, Fills::FILE))
        fills = Fills.read(@root)
        say "#{fills.summary} (#{@prog} check lists them)" unless fills.empty?
        took = now - start
        File.write(File.join(@out, "built"),
                   Record.text(stamp: @kit.stamp, aot: settings.aot, main: settings.main, flags: flags.text,
                               started: started, seconds: format("%.1f", took),
                               sources: [File.realpath(settings.path), *sources.reject { |f| f.start_with?(@out + "/") },
                                         *rbs_files(settings), *(settings.jit == "static" && jit ? [File.join(@root, Profile::FILE)] : [])]))
        say "built #{OUT}/fluxpinel in #{seconds(took)}"
        if settings.shared_jit?
          cache = JitCache.new(@prog, @kit, @root)
          cache.kernel_iface(source, File.join(@work, "kernel.c")) if @kit.iface? && aot
          cache.compile(JitCache.min) if JitCache.profile?(@root)
        end
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def seconds(t)
        format("%.1f s", t)
      end

      def say(text)
        $stderr.puts "#{@prog}: #{text}"
      end

      def step(what, quiet: false)
        say what unless quiet
        @state&.step(what)
        start = now
        yield
        File.write(@log, "# #{what}: #{seconds(now - start)}\n", mode: "a")
      end

      # Runs a line of the shell in the project, with its output in the log.
      # A failure shows the end of the log.
      def sh(line)
        File.write(@log, "$ #{line}\n", mode: "a")
        return if system("cd #{@root.shellescape} && { #{line}; } >> #{@log.shellescape} 2>&1")
        tail = File.readlines(@log).last(30).join
        raise Failure, "the build failed. The end of #{OUT}/build.log:\n#{tail}"
      end

      # The flags of the project, in work/spin.flags: `spin flags` finds the
      # packages of [dependencies] and compiles their C code. A package
      # with a build step of its own needs the consent of the user (ALLOW);
      # spin has no terminal here, so it asks no question.
      def spin_flags(allow)
        out = File.join(@work, FLAGS)
        sh([@kit.spin, "flags", *(allow ? [ALLOW] : [])].shelljoin + " > #{out.shellescape} < /dev/null")
      end

      # the build of Fluxpinel has threads: a package has an object for it
      def threads?
        @kit.cflags.split.include?("-DSP_THREADS")
      end

      def spinel(source, kernel_c, settings, flags)
        args = [@kit.spinel, source, "-c", "-o", kernel_c, "--force", "--int-overflow", @kit.overflow,
                "-I", @kit.kernel, "--ext-init", "fx_kernel_init", "--ext-class", "all"]
        args.push("--ext-entry", settings.main) if settings.main
        args.push("--rbs", rbs_dir(settings)) if settings.rbs
        args.push("--unit-root") if settings.shared_jit?
        sh(args.shelljoin + " " + flags.text)
      end

      # The kernel with the native variants of the methods of the profile
      # (jit.rb): a file that requires the file of aot and the unit, or
      # nil when the unit has no variant. FLUXPINEL_JIT=force takes each
      # method that ran once, for the tests; else a method needs JIT_MIN
      # calls.
      JIT_MIN = 1000
      def jit_unit(settings, source)
        profile = File.join(@root, Profile::FILE)
        return nil unless File.file?(profile)
        min = ENV["FLUXPINEL_JIT"] == "force" ? 1 : JIT_MIN
        jit = Jit.new(spinel: @kit.spinel, kernel: @kit.kernel, overflow: @kit.overflow, work: @work,
                      cc: [*(@kit.cpath.empty? ? [] : ["CPATH=#{@kit.cpath.shellescape}"]), @kit.cc].join(" "),
                      cflags: @kit.cflags)
        text, rows = jit.unit(Profile.read(profile)["methods"], min: min)
        File.write(File.join(@work, "jit_left_out.txt"),
                   jit.left_out.map { |m, why| "#{m['file']}:#{m['line']} #{m['name']}: #{why}\n" }.join)
        return nil unless text
        say "the unit has #{rows} native variants (#{jit.left_out.size} methods left out: #{OUT}/work/jit_left_out.txt)"
        File.write(File.join(@work, "jit.rb"), text)
        main = File.join(@work, "jit_kernel.rb")
        File.write(main, "#{source ? "require_relative #{Jit.relative(source, @work).inspect}\n" : ''}require_relative \"jit\"\n")
        main
      end

      # The directory of the RBS files (rbs of [fluxpinel]), which spinel
      # trusts with no check (docs/rbs-extract.md of spinel).
      def rbs_dir(settings)
        dir = File.expand_path(settings.rbs, @root)
        raise Failure, "#{settings.path}: rbs names #{settings.rbs}, which is not a directory" unless File.directory?(dir)
        dir
      end

      def rbs_files(settings)
        settings.rbs ? Dir.glob(File.join(rbs_dir(settings), "**", "*.rbs")).sort : []
      end

      # a tool of the kit, which this interpreter runs
      def tool(name, *args, to:)
        sh([RbConfig.ruby, File.join(@kit.tools, name), *args].shelljoin + " > " + File.join(@work, to).shellescape)
      end

      # The binary: Fluxpinel with the kernel, or Fluxpinel alone for a
      # project with no native part of its own (kernel is nil). links are
      # the inputs of the link that the packages and the kernel add.
      def link(kernel, main, links, online: false)
        env = { "CPATH" => @kit.cpath, "LIBRARY_PATH" => @kit.library_path }.reject { |_, v| v.empty? }
        work = @work.shellescape
        src = @kit.src.shellescape
        # the id of the kernel names the directory of the cache of the JIT
        id = kernel && Digest::SHA256.hexdigest(kernel)[0, 16]
        with_kernel = [
          "-DFX_KERNEL=fx_kernel_init", *(main ? ["'-DFX_KERNEL_MAIN=\"#{main}\"'"] : []), "'-DFX_JIT_ID=\"#{id}\"'", *(online ? ["-DFX_JIT_ONLINE"] : []),
          "-include #{src}/kernel_prelude.h", "-include #{work}/kernel.c",
          "-include #{work}/entries.c", "-include #{work}/ivars.c"
        ]
        line = [
          *env.map { |name, value| "#{name}=#{value.shellescape}" },
          @kit.cc, @kit.cflags, "-I#{work}", "-include #{work}/sources.c", *(kernel ? with_kernel : []),
          @kit.flags_of(@kit.off_flags), "-o #{work}/fluxpinel", "#{src}/main.c",
          @kit.flags_of(@kit.native_flags), @kit.libs, links
        ]
        sh(line.reject(&:empty?).join(" "))
      end

      # the defines of the kernel before its include of spinel_rt.h, for
      # kernel_prelude.h of the kit
      def defines_of(kernel)
        head = kernel.lines.take_while { |l| !l.start_with?('#include "spinel_rt.h"') }
        head.grep(/\A#define/).join
      end

      # the libraries that the kernel binds (ffi_lib): spinel names each one
      # in a comment of the kernel C
      def links_of(kernel)
        kernel.scan(%r{^/\* SPINEL_LINK: (.*) \*/$}).flatten.uniq.sort.join(" ")
      end

      # The source files of the kernel, as real paths: the #line directives
      # name them.
      def sources_of(kernel)
        Build.sources_of(kernel, @root)
      end

      def self.sources_of(kernel, root)
        files = kernel.scan(/^#line \d+ "([^"<]*)"/).flatten.uniq
        files.map { |f| File.expand_path(f, root) }.select { |f| File.file?(f) }.map { |f| File.realpath(f) }.uniq.sort
      end

      # The files of the project and of its packages in the kernel, for the
      # require of the interpreter (src/load.c, FX_KERNEL_SOURCES), and the
      # directories of the packages for $LOAD_PATH (src/main.c,
      # FX_XPIN_LOAD_PATH). A file outside them (a library of spinel) is
      # not in the list: the interpreter has its own copy of such a library.
      def sources_c(sources, flags)
        inside = [@root, *flags.dirs].select { |d| File.directory?(d) }.map { |d| File.realpath(d) + "/" }
        rows = sources.select { |f| inside.any? { |d| f.start_with?(d) } }.map { |f| "  #{f.inspect},\n" }
        path = flags.dirs.empty? ? "" : "#define FX_XPIN_LOAD_PATH #{flags.dirs.join(':').inspect}\n"
        "#define FX_KERNEL_SOURCES 1\n#{path}static const char *const fx_kernel_sources[] = {\n#{rows.join}  0\n};\n"
      end
    end
  end
end
