# jit_cache.rb -- the shared objects of native variants in the cache of
# the JIT (layer 2, docs/jit.md).
#
#   xpin jit compile [--min N]   compiles the methods of the profile with N
#                                calls or more (1000 by default) to one
#                                shared object in the cache of the binary
#                                of `xpin build`, which loads it at start
#   xpin jit clear               removes the shared objects of the binary
#   xpin jitd [--once]           compiles again each time a run adds to
#                                the profile: a new .fluxpinel/profile.json,
#                                or a profile in .fluxpinel/runs/ (the run
#                                had FLUXPINEL_PROFILE=.fluxpinel/runs/%p.json)
#
# The binary tells the directory of its cache (FLUXPINEL_JIT_INFO, src/jit.c):
# the id of its kernel under ~/.cache/fluxpinel/jit. A compile writes one
# unit, fxjitBASE.so, with the methods of the profile, and removes the
# units before it: the methods of a unit that a def took back go out at
# the next compile (the compaction of the design). The profile of a
# package (profile.json at the top of the package) adds its methods.

require "fileutils"
require "open3"

module Fluxpinel
  module Xpin
    class JitCache
      MIN = 1000
      RUNS = ".fluxpinel/runs"
      # the interface of the kernel in the directory of a binary (kernel_iface)
      IFACE = "kernel.iface"

      def self.iface_of(dir)
        f = File.join(dir, IFACE)
        File.file?(f) ? f : nil
      end

      def self.min
        ENV["FLUXPINEL_JIT"] == "force" ? 1 : MIN
      end

      def self.profile?(root)
        File.file?(File.join(root, Profile::FILE))
      end

      def initialize(prog, kit, root)
        @prog = prog
        @kit = kit
        @root = root
        @binary = File.join(root, Build::OUT, "fluxpinel")
        @work = File.join(root, Build::OUT, "jit")
      end

      def run(args)
        case args.shift
        when "compile" then compile(min_of(args))
        when "clear" then clear
        else raise Failure, "jit takes compile [--min N] or clear"
        end
        0
      end

      # xpin jitd
      def daemon(args)
        once = args.delete("--once")
        raise Failure, "jitd takes --once and no other argument" unless args.empty?
        seen = nil
        loop do
          take_runs
          file = File.join(@root, Profile::FILE)
          at = File.file?(file) ? File.mtime(file) : nil
          if at && at != seen
            seen = at
            # one compile at a time: the loop waits for it
            begin
              compile(self.class.min)
            rescue Failure => e
              say e.message
            end
          end
          return 0 if once
          sleep 2
        end
      end

      # Compiles the methods with min calls or more of the profiles to one
      # unit in the cache.
      def compile(min)
        methods = profiles.reduce({ "methods" => [] }) { |a, b| Profile.merge(a, b) }["methods"]
        dir, ncls = info
        FileUtils.mkdir_p(dir)
        File.chmod(0o700, dir)
        old = Dir.glob(File.join(dir, "fxjit*.so"))
        used = old.map { |f| f[/fxjit(\d+)\.so\z/, 1].to_i }
        first = (ncls / 64 + 1) * 64
        base = (0..).lazy.map { |k| first + (64 * k) }.find { |b| !used.include?(b) }
        FileUtils.mkdir_p(@work)
        jit = Jit.new(spinel: @kit.spinel, kernel: @kit.kernel, overflow: @kit.overflow, work: @work,
                      cc: [*(@kit.cpath.empty? ? [] : ["CPATH=#{@kit.cpath.shellescape}"]), @kit.cc].join(" "),
                      cflags: @kit.cflags, iface: JitCache.iface_of(dir))
        text, rows = jit.unit(methods, min: min, base: base)
        File.write(File.join(@work, "left_out.txt"),
                   jit.left_out.map { |m, why| "#{m['file']}:#{m['line']} #{m['name']}: #{why}\n" }.join)
        unless text
          say "jit: no method of the profile goes in (#{Build::OUT}/jit/left_out.txt)"
          return
        end
        so = File.join(@work, "fxjit#{base}.so")
        why = jit.shared(text, so)
        raise Failure, "jit: the unit does not compile: #{why}" if why
        File.chmod(0o755, so)
        File.rename(so, File.join(dir, File.basename(so)))
        old.each { |f| File.delete(f) }
        # macOS checks a new shared object at its first dlopen (seconds):
        # the binary loads the unit once here, so a run of the program
        # does not pay the check
        Open3.capture3({ "FLUXPINEL_JIT" => nil }, @binary, "-e", "")
        say "jit: #{rows} native variants in #{File.join(dir, File.basename(so))} " \
            "(#{jit.left_out.size} methods left out: #{Build::OUT}/jit/left_out.txt)"
      end

      # Writes the interface of the classes of the kernel of the binary
      # (KernelIface) to its directory of the cache, where each compile of
      # a unit reads it. rb is the file of the kernel, c its C.
      def kernel_iface(rb, c)
        dir, = info
        FileUtils.mkdir_p(dir)
        File.chmod(0o700, dir)
        got = KernelIface.write(spinel: @kit.spinel, rb: rb, c: c, dir: @work)
        if File.file?(got)
          FileUtils.cp(got, File.join(dir, IFACE))
        else
          FileUtils.rm_f(File.join(dir, IFACE))
          say "jit: the units call no class of the kernel: #{got}"
        end
      end

      def clear
        dir, = info
        Dir.glob(File.join(dir, "fxjit*.so")).each { |f| File.delete(f) }
      end

      private

      def say(text)
        $stderr.puts "#{@prog}: #{text}"
      end

      def min_of(args)
        return MIN if args.empty?
        raise Failure, "jit compile takes --min N" unless args.size == 2 && args[0] == "--min" && args[1] =~ /\A\d+\z/
        args[1].to_i
      end

      # The directory of the cache of the binary and the count of the class
      # ids of its kernel.
      def info
        raise Failure, "no #{Build::OUT}/fluxpinel: #{@prog} build makes one" unless File.executable?(@binary)
        out, st = Open3.capture2({ "FLUXPINEL_JIT_INFO" => "1" }, @binary, "-e", "")
        unless st.success? && (m = out.match(/\A(\S+)\t(\d+)\t(.+)\n\z/))
          raise Failure, "#{Build::OUT}/fluxpinel loads no shared object: [fluxpinel] of spin.toml needs " \
                         "jit = \"offline\" or \"online\", and then #{@prog} build"
        end
        [m[3], m[2].to_i]
      end

      # The profile of the project and the ones of its packages. A file of
      # a package profile is relative to the package.
      def profiles
        own = File.join(@root, Profile::FILE)
        list = File.file?(own) ? [Profile.read(own)] : []
        package_dirs.each do |d|
          f = File.join(d, "profile.json")
          next unless File.file?(f)
          p = Profile.read(f)
          p["methods"].each do |m|
            file = File.expand_path(m["file"], d)
            m["file"] = File.exist?(file) ? File.realpath(file) : file
          end
          list << p
        end
        list
      end

      def package_dirs
        file = File.join(@root, Build::OUT, "work", Build::FLAGS)
        File.file?(file) ? Flags.new(File.read(file), false).dirs : []
      end

      # the profiles of the runs (RUNS) go into the profile of the project
      def take_runs
        runs = Dir.glob(File.join(@root, RUNS, "*.json")).sort
        return if runs.empty?
        file = File.join(@root, Profile::FILE)
        all = File.file?(file) ? Profile.read(file) : { "methods" => [] }
        runs.each do |r|
          all = Profile.merge(all, Profile.read(r))
        rescue Failure
          nil
        ensure
          File.delete(r)
        end
        FileUtils.mkdir_p(File.dirname(file))
        File.write(file, JSON.pretty_generate(all))
      end
    end
  end
end
