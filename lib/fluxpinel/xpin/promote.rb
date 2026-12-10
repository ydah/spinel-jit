# promote.rb -- xpin promote: what the profile proposes for the next
# build (layer 1 of the JIT, docs/jit.md).
#
#   xpin promote [--min N] [--write]
#
# It reads .fluxpinel/profile.json (`xpin profile`) and takes the methods
# that the program called N times or more (1000 by default).
#
# 1. The files of those methods, the hottest first, are the candidates
#    for `aot`. A file that spinel refuses (`xpin check FILE`) is left
#    out, with the places that spinel refuses.
# 2. An RBS file for each candidate goes to sig/: a parameter or a return
#    whose kind was always one gets that type, any other gets untyped.
# 3. The lines `require_relative` that the file of `aot` lacks are shown
#    as a diff.
#
# It writes nothing with no --write: spinel trusts an RBS type and does
# not check it (docs/rbs-extract.md of spinel), and a kind that the runs
# saw alone is not a proof that no other kind comes.

require "fileutils"

module Fluxpinel
  module Xpin
    class Promote
      MIN = 1000
      SIG = "sig"

      def initialize(prog, kit, root)
        @prog = prog
        @kit = kit
        @root = File.realpath(root)
      end

      def run(args)
        write = !args.delete("--write").nil?
        min = MIN
        if (i = args.index("--min"))
          min = Integer(args[i + 1].to_s, exception: false) or raise Failure, "--min takes a count"
          args.slice!(i, 2)
        end
        raise Failure, "promote takes --min N and --write (#{@prog} promote [--min N] [--write])" unless args.empty?
        file = File.join(@root, Profile::FILE)
        raise Failure, "no #{Profile::FILE}: #{@prog} profile makes it" unless File.file?(file)
        settings = Settings.read(File.join(@root, "spin.toml"))
        aot = settings.aot && File.expand_path(settings.aot, @root)
        hot = Profile.read(file)["methods"].select { |m| m["calls"] >= min && mine?(m["file"]) && m["file"] != aot }
        if hot.empty?
          puts "no method of the project has #{min} calls or more in #{Profile::FILE}"
          return 0
        end
        check = Check.new(@prog, @kit, @root)
        files = hot.group_by { |m| m["file"] }.sort_by { |_, ms| -ms.sum { |m| m["calls"] } }
        chosen = []
        files.each do |path, ms|
          rel = path.delete_prefix(@root + "/")
          report = check.report_of(rel)
          calls = ms.sum { |m| m["calls"] }
          if !report.ok
            puts "skip #{rel} (#{calls} calls): spinel does not read it"
            report.output.first(3).each { |line| puts "  #{line}" }
          elsif !report.refusals.empty?
            puts "skip #{rel} (#{calls} calls): spinel cannot compile #{report.refusals.size} place(s)"
            report.refusals.each { |line| puts "  #{line}" }
          else
            puts "aot: #{rel} (#{calls} calls in #{ms.size} method(s))"
            chosen << [rel, ms]
          end
        end
        return 0 if chosen.empty?
        chosen.each do |rel, ms|
          sig = File.join(SIG, rel.delete_prefix("lib/").sub(/\.rb\z/, ".rbs"))
          text = Promote.rbs(ms)
          puts "#{write ? 'write' : 'would write'} #{sig}:"
          text.each_line { |line| puts "  #{line}" }
          if write
            FileUtils.mkdir_p(File.dirname(File.join(@root, sig)))
            File.write(File.join(@root, sig), text)
          end
        end
        requires(settings, aot, chosen.map(&:first), write)
        puts "[fluxpinel] of spin.toml needs rbs = \"#{SIG}\" for #{@prog} build to read #{SIG}/" unless settings.rbs
        0
      end

      # The RBS text of the methods of one file, by their owners.
      def self.rbs(methods)
        out = +""
        methods.group_by { |m| [m["owner"], m["module"]] }.each do |(owner, is_module), ms|
          out << "#{is_module ? 'module' : 'class'} #{owner}\n"
          ms.sort_by { |m| m["line"] }.each do |m|
            out << "  def #{m['singleton'] ? 'self.' : ''}#{m['name']}: #{signature(m)}\n"
          end
          out << "end\n"
        end
        out
      end

      # (A, B) -> R: the kind of each place when the rows agree on one
      # that is a type of RBS (a name with no parenthesis), else untyped
      def self.signature(m)
        rows = m["varied"] ? [] : m["rows"]
        argc = rows.map { |r| r["args"].size }.uniq
        return "(*untyped) -> untyped" if rows.empty? || argc.size != 1
        args = (0...argc[0]).map { |i| type_of(rows.map { |r| r["args"][i] }) }
        "(#{args.join(', ')}) -> #{type_of(rows.map { |r| r['ret'] })}"
      end

      def self.type_of(kinds)
        kinds = kinds.uniq
        kinds.size == 1 && kinds[0] && !kinds[0].include?("(") ? kinds[0] : "untyped"
      end

      private

      def mine?(file)
        file.start_with?(@root + "/") && !file.start_with?(File.join(@root, "build") + "/")
      end

      # the lines of the file of aot for the files, as a diff
      def requires(settings, aot, files, write)
        if aot.nil?
          puts "the project has no aot: aot = \"lib/aot.rb\" in [fluxpinel] of spin.toml, with this file:"
          files.each { |f| puts "  require_relative #{('../' + f).sub(%r{\A\.\./lib/}, '').sub(/\.rb\z/, '').inspect}" }
          return
        end
        text = File.read(aot)
        dir = File.dirname(aot)
        lines = files.map do |f|
          rel = relative(File.join(@root, f), dir).sub(/\.rb\z/, "")
          "require_relative #{rel.inspect}"
        end.reject { |line| text.include?(line) }
        return if lines.empty?
        puts "--- #{settings.aot}"
        puts "+++ #{settings.aot}"
        lines.each { |line| puts "+#{line}" }
        File.write(aot, text.end_with?("\n") || text.empty? ? text + lines.join("\n") + "\n" : "#{text}\n#{lines.join("\n")}\n") if write
      end

      def relative(path, dir)
        a = path.split("/")
        b = dir.split("/")
        a.shift && b.shift while !a.empty? && !b.empty? && a[0] == b[0]
        (([".."] * b.size) + a).join("/")
      end
    end
  end
end
