# jit.rb -- the unit of native variants that the profile asks for (layer 2
# of the JIT, docs/jit.md).
#
# Jit#unit takes the methods of a profile (xpin profile) and writes one
# Ruby file, the module FxJit: for each method that the program called
# min times or more, a singleton method for each of its most common
# combinations of kinds (FX_JIT_VARIANTS), with the body of the def and an
# inline RBS type. spinel compiles the file with the kernel of a host
# build (`xpin build` with jit = "static", make test-jit), or as a unit of
# its own, a shared object that the host loads from the cache of the JIT
# (Jit#shared). FxJit.jit_table tells the interpreter which def each
# variant stands for (src/jit.c).
#
# A method goes in only when its body has nothing that a variant cannot
# do as the def does:
#
# - the def is at the top level or of self (def self.m), and its
#   parameters are required ones
# - the body does not read self, an ivar, a cvar, a global, a constant of
#   the program, a block of the call, __FILE__ or __method__, and does not
#   call eval, send or their kin
# - each call with no receiver is a function of Kernel or a method of the
#   unit with one variant; that call checks the row of the variant first
#   (Fluxpinel.jit_ok) and calls the interpreter when a def took it back
# - each argument is an Integer, a Float, a String, a Symbol, true or
#   false, so a variant never gets a copy of an Array or a Hash
#
# spinel has the last word: a method that it refuses is left out (check).

require "prism"
require "open3"
require "fileutils"
require "shellwords"

module Fluxpinel
  module Xpin
    class Jit
      VARIANTS = 4
      KINDS = %w[Integer Float String Symbol bool].freeze
      # the functions of Kernel that a body can call with no receiver
      FUNCTIONS = %w[puts print p format sprintf raise Integer Float String Array loop sleep catch throw
                     pp printf putc].freeze
      # the constants that a body can name: classes of spinel
      CONSTANTS = %w[Math Integer Float String Symbol Array Hash Comparable Kernel StandardError ArgumentError
                     TypeError RuntimeError ZeroDivisionError RangeError IndexError KeyError NotImplementedError
                     FloatDomainError StopIteration FrozenError NameError NoMethodError].freeze
      CALLS = %w[eval binding define_method method_missing send __send__ public_send instance_eval instance_exec
                 class_eval module_eval class_exec module_exec instance_variable_get instance_variable_set
                 instance_variables local_variables block_given? iterator? require require_relative load
                 autoload exit exit! abort at_exit caller caller_locations rand srand __method__ __callee__
                 __dir__ method methods respond_to? singleton_class extend include prepend
                 define_singleton_method remove_method undef_method alias_method set_trace_func
                 trap fork spawn system exec ` gets readline readlines select open].freeze
      NODES = [Prism::SelfNode, Prism::InstanceVariableReadNode, Prism::InstanceVariableWriteNode,
               Prism::InstanceVariableOperatorWriteNode, Prism::InstanceVariableOrWriteNode,
               Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableTargetNode,
               Prism::ClassVariableReadNode, Prism::ClassVariableWriteNode, Prism::ClassVariableOperatorWriteNode,
               Prism::ClassVariableOrWriteNode, Prism::ClassVariableAndWriteNode, Prism::ClassVariableTargetNode,
               Prism::GlobalVariableReadNode, Prism::GlobalVariableWriteNode, Prism::GlobalVariableOperatorWriteNode,
               Prism::GlobalVariableOrWriteNode, Prism::GlobalVariableAndWriteNode, Prism::GlobalVariableTargetNode,
               Prism::BackReferenceReadNode, Prism::NumberedReferenceReadNode, Prism::YieldNode, Prism::SuperNode,
               Prism::ForwardingSuperNode, Prism::BlockArgumentNode, Prism::DefNode, Prism::ClassNode,
               Prism::ModuleNode, Prism::SingletonClassNode, Prism::SourceFileNode, Prism::SourceLineNode,
               Prism::SourceEncodingNode, Prism::XStringNode, Prism::InterpolatedXStringNode,
               Prism::ConstantWriteNode, Prism::ConstantPathWriteNode, Prism::ConstantOperatorWriteNode,
               Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode, Prism::ConstantPathOperatorWriteNode,
               Prism::ConstantPathOrWriteNode, Prism::ConstantPathAndWriteNode, Prism::AliasMethodNode,
               Prism::UndefNode, Prism::MatchLastLineNode, Prism::InterpolatedMatchLastLineNode,
               Prism::FlipFlopNode, Prism::PreExecutionNode, Prism::PostExecutionNode, Prism::ForwardingArgumentsNode,
               Prism::DefinedNode].freeze

      # One method of the profile that can go in: its def, its rows and
      # the calls of its body to rewrite.
      Cand = Struct.new(:m, :def, :src, :rows, :calls, :index, :why)

      attr_reader :left_out

      # spinel and the kernel directory of the build kit; overflow is the
      # --int-overflow of the build; cc and cflags compile the C of
      # spinel, as the build does (the C compiler finds what spinel
      # writes wrong)
      def initialize(spinel:, kernel:, overflow:, work:, cc:, cflags:)
        @spinel = spinel
        @cc = cc
        @cflags = cflags
        @kernel = kernel
        @overflow = overflow
        @work = work
        @left_out = []
      end

      # The text of the unit for the methods of the profile, and the
      # number of its variants. nil when no method goes in.
      def unit(methods, min:, base: 0)
        @parsed = {}
        @base = base
        cands = methods.select { |m| m["calls"] >= min }.filter_map { |m| candidate(m) }
        loop do
          resolve(cands)
          rows = 0
          cands.each { |c| c.index = rows; rows += c.rows.size }
          return nil if cands.empty?
          text = source(cands)
          bad = check(text, cands)
          return [text, rows] if bad.empty?
          bad.each { |c, why| @left_out << [c.m, why] }
          cands -= bad.map(&:first)
        end
      end

      # The C compiler and its flags for a shared object of a unit.
      SHARED = RUBY_PLATFORM.include?("darwin") ? "-shared -undefined dynamic_lookup" : "-shared"

      # Compiles text, a unit of base (Jit#unit), to the shared object so:
      # spinel --unit fxjitBASE, then the C compiler. Answers the words of
      # the one that failed, or nil.
      def shared(text, so)
        name = "fxjit#{@base}"
        rb = File.join(@work, "#{name}.rb")
        c = File.join(@work, "#{name}.c")
        File.write(rb, text)
        out, st = Open3.capture2e(@spinel, rb, "-c", "-o", c, "--force", "--int-overflow", @overflow,
                                  "--unit", name, "--unit-base", @base.to_s, "--ext-class", "all")
        return "spinel: #{why_of(out)}" unless st.success?
        o = File.join(@work, "#{name}.o")
        out, st = Open3.capture2e("#{@cc} #{@cflags} -w -fPIC -c #{c.shellescape} -o #{o.shellescape} && " \
                                  "#{@cc} #{SHARED} #{o.shellescape} -o #{so.shellescape}")
        st.success? ? nil : "cc: #{why_of(out)}"
      end

      # FNV-1a, 64 bits, of the text of a def (fx_jit_fnv of src/jit.c)
      def self.fnv(text)
        h = 0xcbf29ce484222325
        text.each_byte { |b| h = ((h ^ b) * 0x100000001b3) & 0xffffffffffffffff }
        h.to_s(16)
      end

      private

      def leave(m, why)
        @left_out << [m, why]
        nil
      end

      def candidate(m)
        return leave(m, "its kinds vary") if m["varied"]
        return leave(m, "not a method of the top level or of self") unless m["singleton"] || m["owner"] == "Object"
        src, root = parse(m["file"])
        return leave(m, "its file does not parse") unless root
        d = find_def(root, m["name"], m["line"])
        return leave(m, "no def at its line") unless d
        return leave(m, "a def of a receiver") if d.receiver && !d.receiver.is_a?(Prism::SelfNode)
        ps = d.parameters
        if ps && (!ps.optionals.empty? || ps.rest || !ps.posts.empty? || !ps.keywords.empty? || ps.keyword_rest || ps.block)
          return leave(m, "its parameters are not required ones")
        end
        body = d.body
        return leave(m, "an empty body") unless body
        return leave(m, "a rescue of the def") if body.is_a?(Prism::BeginNode) && body.begin_keyword_loc.nil?
        rows = m["rows"].select { |r| r["args"].all? { |k| KINDS.include?(k) } && (KINDS + ["nil"]).include?(r["ret"]) }
                        .first(VARIANTS)
        return leave(m, "no row of Integer, Float, String, Symbol or bool arguments and return") if rows.empty?
        calls = []
        why = scan(body, calls)
        return leave(m, why) if why
        Cand.new(m, d, src, rows, calls, 0, nil)
      end

      def parse(file)
        @parsed[file] ||= begin
          src = File.binread(file)
          r = Prism.parse(src, filepath: file)
          [src, r.success? ? r.value : nil]
        rescue SystemCallError
          [nil, nil]
        end
      end

      def find_def(node, name, line)
        return node if node.is_a?(Prism::DefNode) && node.name.to_s == name && node.location.start_line == line
        node.compact_child_nodes.each do |c|
          d = find_def(c, name, line)
          return d if d
        end
        nil
      end

      # The reason that the body cannot go in, or nil. calls gets the
      # calls of methods of the program, to rewrite.
      def scan(node, calls)
        return "it has #{node.type}" if NODES.any? { |k| node.is_a?(k) }
        case node
        when Prism::ConstantReadNode
          return "it reads the constant #{node.name}" unless CONSTANTS.include?(node.name.to_s)
        when Prism::ConstantPathNode
          return "it reads the constant #{node.slice}" unless node.parent.nil? || CONSTANTS.include?(node.slice.split("::").first)
        when Prism::CallNode
          name = node.name.to_s
          return "it calls #{name}" if CALLS.include?(name)
          return "a call with a block argument" if node.block.is_a?(Prism::BlockArgumentNode)
          if node.receiver.nil? || node.receiver.is_a?(Prism::ConstantReadNode) && !CONSTANTS.include?(node.receiver.name.to_s)
            unless node.receiver.nil? && FUNCTIONS.include?(name)
              return "a call of #{name} with a block" if node.block
              calls << node
              (node.arguments&.arguments || []).each do |a|
                return "a splat or keyword argument" if a.is_a?(Prism::SplatNode) || a.is_a?(Prism::KeywordHashNode)
                why = scan(a, calls)
                return why if why
              end
              return nil
            end
          end
        end
        node.compact_child_nodes.each do |c|
          why = scan(c, calls)
          return why if why
        end
        nil
      end

      # The callee of each call in the unit: a method of the unit with one
      # variant and the count of the call. A caller of anything else
      # leaves, and the check repeats until no caller leaves.
      def resolve(cands)
        loop do
          by = cands.to_h { |c| [[c.m["owner"], c.m["singleton"], c.m["name"]], c] }
          bad = cands.select do |c|
            c.why = nil
            c.calls.any? do |call|
              callee = callee_of(by, c, call)
              ok = callee && callee.rows.size == 1 && callee.rows[0]["args"].size == (call.arguments&.arguments || []).size
              c.why = "it calls #{call.name}, which is not in the unit with one variant" unless ok
              !ok
            end
          end
          return if bad.empty?
          bad.each { |c| @left_out << [c.m, c.why] }
          cands.replace(cands - bad)
        end
      end

      def callee_of(by, c, call)
        if call.receiver
          by[[call.receiver.name.to_s, true, call.name.to_s]]
        else
          (c.m["singleton"] && by[[c.m["owner"], true, call.name.to_s]]) || by[["Object", false, call.name.to_s]]
        end
      end

      def variant(c, i)
        "j#{c.index + i}_#{c.m['name'].gsub('?', '_p').gsub('!', '_b').gsub(/\W/, '_')}"
      end

      def source(cands)
        by = cands.to_h { |c| [[c.m["owner"], c.m["singleton"], c.m["name"]], c] }
        kernel = File.join(@kernel, "fluxpinel")
        out = +"# The native variants of the methods of a profile (lib/fluxpinel/xpin/jit.rb).\n"
        out << "require_relative #{relative(kernel, @work).inspect}\n\nmodule FxJit\n"
        table = +""
        @lines = {}
        cands.each do |c|
          deps = c.calls.map { |call| callee_of(by, c, call).index }.uniq
          body = text(c, c.def.body.location.start_offset, c.def.body.location.end_offset, by)
          params = c.def.parameters ? c.def.parameters.requireds.map { |p| p.name.to_s } : []
          c.rows.each_with_index do |r, i|
            ret = KINDS.include?(r["ret"]) ? r["ret"] : "untyped"
            first = out.count("\n") + 1
            out << "  # #{File.basename(c.m['file'])}:#{c.m['line']} #{c.m['name']}\n"
            out << "  #: (#{r['args'].join(', ')}) -> #{ret}\n"
            out << "  def self.#{variant(c, i)}(#{params.join(', ')})\n    #{body.gsub("\n", "\n    ")}\n  end\n"
            (first..out.count("\n")).each { |n| @lines[n] = c }
            table << [c.m["file"], c.m["line"], c.m["name"], c.m["owner"], c.m["singleton"] ? 1 : 0,
                      variant(c, i), r["args"].join(","), deps.join(","), Jit.fnv(c.def.slice)].join("\t") << "\n"
          end
        end
        out << "\n  def self.jit_table = #{table.inspect}\nend\n"
      end

      # the text of the source from s to e, with each call of the unit
      # rewritten
      def text(c, s, e, by)
        out = +""
        at = s
        c.calls.select { |n| n.location.start_offset >= s && n.location.end_offset <= e }
               .reject { |n| c.calls.any? { |o| o != n && o.location.start_offset <= n.location.start_offset && o.location.end_offset >= n.location.end_offset && o.location.start_offset >= s && o.location.end_offset <= e } }
               .sort_by { |n| n.location.start_offset }.each do |n|
          out << c.src.byteslice(at, n.location.start_offset - at)
          callee = callee_of(by, c, n)
          args = (n.arguments&.arguments || []).map { |a| text(c, a.location.start_offset, a.location.end_offset, by) }
          row = @base * 65536 + callee.index
          out << "(Fluxpinel.jit_ok(#{row}) != 0 ? FxJit.#{variant(callee, 0)}(#{args.join(', ')}) : " \
                 "Fluxpinel.jit_call(#{row}, [#{args.join(', ')}]))"
          at = n.location.end_offset
        end
        out << c.src.byteslice(at, e - at)
        out.force_encoding(Encoding::UTF_8)
      end

      # spinel on the unit: the methods at the lines that it refuses. With
      # no line in its words, each method on its own.
      def check(text, cands)
        FileUtils.mkdir_p(@work)
        file = File.join(@work, "jit_check.rb")
        File.write(file, text)
        out, ok = spinel(file)
        return [] if ok
        bad = out.scan(/jit_check\.rb:(\d+)/).flatten.map { |n| @lines[n.to_i] }.compact.uniq
        return bad.map { |c| [c, "spinel: #{why_of(out)}"] } unless bad.empty?
        cands.filter_map do |c|
          File.write(file, source(closure(c, cands)))
          o, ok1 = spinel(file)
          [c, "spinel: #{why_of(o)}"] unless ok1
        end.then { |l| l.empty? ? cands.map { |c| [c, "spinel: #{why_of(out)}"] } : l }
      end

      # c and the methods of the unit that it calls, and theirs
      def closure(c, cands)
        by = cands.to_h { |x| [[x.m["owner"], x.m["singleton"], x.m["name"]], x] }
        all = [c]
        all.each { |x| x.calls.each { |call| (d = callee_of(by, x, call)) && !all.include?(d) && all << d } }
        all.each_with_index.reduce(0) { |n, (x, _)| x.index = n; n + x.rows.size }
        all
      end

      def why_of(out)
        out.lines.map(&:strip).reject(&:empty?).first.to_s[0, 200]
      end

      def spinel(file)
        c = File.join(@work, "jit_check.c")
        mode = @base.positive? ? ["--unit", "fxjit#{@base}", "--unit-base", @base.to_s] : ["--ext-init", "fx_kernel_init"]
        out, st = Open3.capture2e(@spinel, file, "-c", "-o", c, "--force",
                                  "--int-overflow", @overflow, *mode, "--ext-class", "all")
        return [out, false] unless st.success?
        out, st = Open3.capture2e("#{@cc} #{@cflags} -fsyntax-only -w #{c.shellescape}")
        [out.lines.grep(/error:/).join, st.success?]
      end

      def relative(path, dir) = Jit.relative(path, dir)

      # path as a require_relative from a file in dir names it. Both are
      # real paths, as spinel reads the one of the file (/tmp of macOS is
      # /private/tmp).
      def self.relative(path, dir)
        real = ->(f) { File.exist?(f) ? File.realpath(f) : File.expand_path(f) }
        a = real.(path).split("/")
        b = real.(dir).split("/")
        a.shift && b.shift while !a.empty? && !b.empty? && a[0] == b[0]
        (([".."] * b.size) + a).join("/")
      end
    end
  end
end
