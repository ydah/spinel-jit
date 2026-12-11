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
# A variant takes self first (__self), then the arguments of the def. A
# method goes in only when its body has nothing that a variant cannot do
# as the def does:
#
# - its parameters are required ones
# - the body does not read a cvar, a global, a constant of the program,
#   __FILE__ or __method__, and does not call eval, send or their kin
# - self is __self; an ivar is a call of the interpreter on __self
#   (Fluxpinel.jit_ivar, jit_ivar_set)
# - a call with no receiver (or on self) is loop, catch or throw, a method
#   of the unit with one variant, or else a call of the interpreter on
#   __self (Fluxpinel.jit_self). A call of the unit checks the row of the
#   variant first (Fluxpinel.jit_ok) and calls the interpreter when a def
#   took it back. Only a def of the top level or of a module calls a
#   variant so: self of another def can be of a class that has its own
#   method of the name.
# - a call on a value stays in the variant only when the value is surely
#   a builtin one (klass): an argument, a literal, or what a builtin
#   method of one answers. Else the interpreter makes the call
#   (Fluxpinel.jit_send), as spinel knows no method of the program.
# - a variant that calls the interpreter runs in a frame of its method,
#   for the backtrace, super and method_missing; each call names its
#   place in the source
# - yield and block_given? stay: the variant takes the block of the call
# - each argument is an Integer, a Float, a String, a Symbol, true, false,
#   an Array or a Hash: the interpreter makes each Array an
#   Array[untyped] and each Hash a Hash[untyped, untyped], and the variant
#   gets the same object; or an object of a class of the kernel, when the
#   unit uses the interface of the kernel (KernelIface): a call of a method
#   of that interface on it, or on the class, is a call of the kernel
#
# spinel has the last word: a method that it refuses is left out (check).

require "prism"
require "open3"
require "fileutils"
require "shellwords"
require "set"
require_relative "kernel_iface"

module Fluxpinel
  module Xpin
    class Jit
      VARIANTS = 4
      KINDS = %w[Integer Float String Symbol bool].freeze
      ARG_KINDS = (KINDS + ["Array[untyped]", "Hash[untyped, untyped]"]).freeze
      # the functions of Kernel that a body can call with no receiver
      FUNCTIONS = %w[loop catch throw].freeze
      # the classes of spinel that a program can add methods to
      BUILTIN = %w[Object Kernel BasicObject Comparable Enumerable Integer Float Numeric String Symbol Array Hash
                   Range NilClass TrueClass FalseClass].freeze
      # the methods of an Array or a Hash that do not look at the elements
      CONTAINER = %w[size length empty? [] []= << push pop shift unshift first last each each_with_index
                     each_index map map! collect select filter reject times dup clear insert delete_at concat
                     key? has_key? fetch keys values each_pair each_key each_value any? all? none? count
                     reverse reverse_each take drop slice each_slice each_cons flat_map filter_map
                     each_with_object inject reduce sum_of to_a to_h store dig values_at].freeze
      # the methods of the builtin values: any other name raises a
      # NoMethodError, which the interpreter makes with the frame
      SCALAR = [Integer, Float, String, Symbol, TrueClass, FalseClass, NilClass]
               .flat_map { |k| k.public_instance_methods.map(&:to_s) }.to_set.freeze
      # the methods of a container that answer one of its elements
      ELEMENT = %w[[] first last pop shift fetch dig inject reduce].freeze
      # the constants that a body can name: classes of spinel
      CONSTANTS = %w[Math Integer Float String Symbol Array Hash Comparable Kernel StandardError ArgumentError
                     TypeError RuntimeError ZeroDivisionError RangeError IndexError KeyError NotImplementedError
                     FloatDomainError StopIteration FrozenError NameError NoMethodError].freeze
      CALLS = %w[eval binding define_method method_missing send __send__ public_send instance_eval instance_exec
                 class_eval module_eval class_exec module_exec instance_variable_get instance_variable_set
                 instance_variables local_variables iterator? require require_relative load
                 autoload exit exit! abort at_exit caller caller_locations rand srand __method__ __callee__
                 __dir__ method methods respond_to? singleton_class extend include prepend
                 define_singleton_method remove_method undef_method alias_method set_trace_func
                 trap fork spawn system exec ` gets readline readlines open proc lambda].freeze
      NODES = [Prism::InstanceVariableTargetNode, Prism::ClassVariableReadNode, Prism::ClassVariableWriteNode, Prism::ClassVariableOperatorWriteNode,
               Prism::ClassVariableOrWriteNode, Prism::ClassVariableAndWriteNode, Prism::ClassVariableTargetNode,
               Prism::GlobalVariableReadNode, Prism::GlobalVariableWriteNode, Prism::GlobalVariableOperatorWriteNode,
               Prism::GlobalVariableOrWriteNode, Prism::GlobalVariableAndWriteNode, Prism::GlobalVariableTargetNode,
               Prism::BackReferenceReadNode, Prism::NumberedReferenceReadNode, Prism::SuperNode,
               Prism::ForwardingSuperNode, Prism::BlockArgumentNode, Prism::DefNode, Prism::ClassNode,
               Prism::ModuleNode, Prism::SingletonClassNode, Prism::SourceFileNode, Prism::SourceLineNode,
               Prism::SourceEncodingNode, Prism::XStringNode, Prism::InterpolatedXStringNode,
               Prism::ConstantWriteNode, Prism::ConstantPathWriteNode, Prism::ConstantOperatorWriteNode,
               Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode, Prism::ConstantPathOperatorWriteNode,
               Prism::ConstantPathOrWriteNode, Prism::ConstantPathAndWriteNode, Prism::AliasMethodNode,
               Prism::UndefNode, Prism::MatchLastLineNode, Prism::InterpolatedMatchLastLineNode,
               Prism::FlipFlopNode, Prism::PreExecutionNode, Prism::PostExecutionNode, Prism::ForwardingArgumentsNode,
               Prism::DefinedNode, Prism::LambdaNode].freeze

      # One method of the profile that can go in: its def, its rows and
      # the nodes of its body to write otherwise.
      # edits are the nodes of the body that the variant writes otherwise:
      # [node, :call] for a call with no receiver of a method of the
      # program, [node, :send] for one on a value of the program,
      # [node, :self], [node, :ivar]; block is whether it yields; locals
      # are the klass of each local (klass).
      Cand = Struct.new(:m, :def, :src, :rows, :edits, :index, :why, :block, :locals)

      attr_reader :left_out

      # spinel and the kernel directory of the build kit; overflow is the
      # --int-overflow of the build; cc and cflags compile the C of
      # spinel, as the build does (the C compiler finds what spinel
      # writes wrong)
      # iface is the interface of the classes of the kernel (KernelIface),
      # or nil
      def initialize(spinel:, kernel:, overflow:, work:, cc:, cflags:, iface: nil)
        @iface = iface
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
        # a unit of its own: the kernel of a static build has no interface
        @iface = nil unless base.positive?
        @kmethods = @iface ? KernelIface.read(@iface) : {}
        @kclasses = @kmethods.keys.map { |k| k[/\A[^#.]+/] }.uniq.to_set
        # ponytail: a method of the program on a builtin class that the
        # profile never saw is not here; a variant that calls it fails
        @program = methods.filter_map { |m| m["name"] if BUILTIN.include?(m["owner"]) }.to_set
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
                                  "--unit", name, "--unit-base", @base.to_s, *uses)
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
        return leave(m, "a method of #{m['owner']}") unless m["owner"].match?(/\A[A-Z]\w*(::[A-Z]\w*)*\z/)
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
        rows = m["rows"].select { |r| r["args"].all? { |k| ARG_KINDS.include?(k) || @kclasses.include?(k) } }
                        .first(VARIANTS)
        return leave(m, "no row of Integer, Float, String, Symbol, bool, Array or Hash arguments") if rows.empty?
        c = Cand.new(m, d, src, rows, [], 0, nil, false, locals_of(d, rows))
        why = scan(body, c)
        return leave(m, why) if why
        c.block = c.edits.any? { |_, k| k == :yield }
        c.edits.reject! { |n, k| k == :yield && !n.is_a?(Prism::YieldNode) }
        c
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

      # :scalar for a value that is surely an Integer, a Float, a String,
      # a Symbol, true, false or nil, :container for an Array or a Hash,
      # nil for any other: a value that can be an object of the program.
      def klass(n, c, by = nil)
        case n
        when Prism::IntegerNode, Prism::FloatNode, Prism::StringNode, Prism::SymbolNode, Prism::TrueNode,
             Prism::FalseNode, Prism::NilNode, Prism::InterpolatedStringNode, Prism::InterpolatedSymbolNode,
             Prism::RationalNode, Prism::ImaginaryNode
          :scalar
        when Prism::ArrayNode, Prism::HashNode then :container
        when Prism::LocalVariableReadNode then c.locals[n.name]
        when Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode then c.locals[n.name]
        when Prism::ParenthesesNode, Prism::StatementsNode
          b = n.is_a?(Prism::ParenthesesNode) ? n.body : n
          b = b.body.last if b.is_a?(Prism::StatementsNode)
          b && klass(b, c, by)
        when Prism::IfNode, Prism::UnlessNode
          a = n.statements && klass(n.statements, c, by)
          e = n.respond_to?(:subsequent) ? n.subsequent : n.else_clause
          e = e.statements if e.is_a?(Prism::ElseNode)
          a && e && a == klass(e, c, by) ? a : nil
        when Prism::AndNode, Prism::OrNode
          a = klass(n.left, c, by)
          a && a == klass(n.right, c, by) ? a : nil
        when Prism::CallNode
          # a variant of the unit that the call runs: the type of its row
          if by && (n.receiver.nil? || n.receiver.is_a?(Prism::SelfNode)) && (d = callee_of(by, c, n))
            ret = d.rows[0]["ret"]
            return kind_klass(ret)
          end
          # a method of a class of the kernel
          if (k = kernel_call(n, c, by))
            return kind_klass(k[1])
          end
          r = n.receiver && klass(n.receiver, c, by)
          name = n.name.to_s
          return nil if !r || @program.include?(name) || !native_args?(n, c, by)
          return :scalar if %w[== != ! < > <= >= <=> size length empty? nil? zero? key? include? to_s to_i
                                to_f to_sym inspect count any? all? none? is_a? frozen?].include?(name)
          return r if r == :scalar
          return nil if ELEMENT.include?(name) || !CONTAINER.include?(name)
          %w[each_with_index each each_pair times].include?(name) || name.end_with?("!") ? nil : :container
        end
      end

      # The klass of each local of def d: the kinds of its rows for a
      # parameter, the meet of what each write gives for the others, nil
      # for a block parameter and any other target.
      def locals_of(d, rows)
        params = d.parameters ? d.parameters.requireds.map(&:name) : []
        init = params.each_with_index.to_h do |p, i|
          ks = rows.map { |r| r["args"][i] }
          [p, if ks.all? { |k| KINDS.include?(k) } then :scalar
              elsif ks.all? { |k| ARG_KINDS.include?(k) && !KINDS.include?(k) } then :container
              elsif ks.uniq.size == 1 && @kclasses.include?(ks[0]) then ks[0]
              end]
        end
        writes = Hash.new { |h, k| h[k] = [] }
        targets = []
        walk = lambda do |n|
          case n
          when Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode,
               Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode
            writes[n.name] << n.value
          when Prism::LocalVariableTargetNode, Prism::RequiredParameterNode, Prism::OptionalParameterNode,
               Prism::BlockLocalVariableNode
            targets << n.name
          end
          n.compact_child_nodes.each { |x| walk.(x) }
        end
        d.body && walk.(d.body)
        c = Cand.new(nil, nil, nil, nil, nil, nil, nil, nil, {})
        all = (writes.keys + targets + params).uniq
        all.each { |l| c.locals[l] = (targets.include?(l) ? nil : init.fetch(l, :scalar)) }
        # down from the top until each write keeps the klass of its local
        loop do
          changed = false
          all.each do |l|
            k = c.locals[l]
            next unless k
            next if writes[l].all? { |v| klass(v, c) == k }
            c.locals[l] = nil
            changed = true
          end
          break unless changed
        end
        c.locals
      end

      def native_args?(n, c, by = nil)
        (n.arguments&.arguments || []).all? { |a| klass(a, c, by) }
      end

      # The reason that the body cannot go in, or nil. c.edits gets the
      # nodes to write otherwise (Cand).
      def scan(node, c, inblock = false)
        edits = c.edits
        return "it has #{node.type}" if NODES.any? { |k| node.is_a?(k) }
        case node
        when Prism::SelfNode
          edits << [node, :self]
          return nil
        when Prism::InstanceVariableReadNode
          edits << [node, :ivar]
          return nil
        when Prism::InstanceVariableWriteNode, Prism::InstanceVariableOperatorWriteNode,
             Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode
          edits << [node, :ivar]
          return scan(node.value, c, inblock)
        when Prism::BlockNode
          inblock = true
        when Prism::YieldNode
          # a break of the block of the call does not go through the
          # native block (loop { yield })
          return "a yield in a block" if inblock
          edits << [node, :yield]
        when Prism::ConstantReadNode
          return "it reads the constant #{node.name}" unless CONSTANTS.include?(node.name.to_s) || @kclasses.include?(node.name.to_s)
        when Prism::ConstantPathNode
          return nil if @kclasses.include?(node.slice.delete_prefix("::"))
          return "it reads the constant #{node.slice}" unless node.parent.nil? || CONSTANTS.include?(node.slice.split("::").first)
        when Prism::EmbeddedStatementsNode
          return "an interpolation of a value of the program" unless node.statements.nil? || klass(node.statements, c)
        when Prism::CaseNode, Prism::CaseMatchNode
          return "a case of a value of the program" unless node.predicate.nil? || klass(node.predicate, c)
        when Prism::MultiWriteNode
          return "a multiple assignment of a value of the program" unless klass(node.value, c)
        when Prism::RangeNode
          return "a range of values of the program" unless [node.left, node.right].compact.all? { |x| klass(x, c) }
        when Prism::IndexOperatorWriteNode, Prism::IndexOrWriteNode, Prism::IndexAndWriteNode,
             Prism::CallOperatorWriteNode, Prism::CallOrWriteNode, Prism::CallAndWriteNode
          return "an assignment on a value of the program" unless node.receiver && klass(node.receiver, c)
        when Prism::CallNode
          name = node.name.to_s
          return "it calls #{name}" if CALLS.include?(name)
          edits << [node, :yield] if name == "block_given?" && node.receiver.nil?
          return "a call with a block argument" if node.block.is_a?(Prism::BlockArgumentNode)
          args = node.arguments&.arguments || []
          return "a splat or keyword argument" if args.any? { |a| a.is_a?(Prism::SplatNode) || a.is_a?(Prism::KeywordHashNode) }
          recv = node.receiver
          if (recv.is_a?(Prism::ConstantReadNode) || recv.is_a?(Prism::ConstantPathNode)) &&
             @kclasses.include?(recv.slice.delete_prefix("::"))
            return "a call of #{recv.slice}.#{name} that the interface of the kernel does not have" unless kernel_call(node, c)
          elsif recv.nil? || recv.is_a?(Prism::SelfNode) ||
                recv.is_a?(Prism::ConstantReadNode) && !CONSTANTS.include?(recv.name.to_s)
            unless recv.nil? && (FUNCTIONS.include?(name) || name == "block_given?")
              return "a call of #{name} with a block" if node.block
              return "a call of #{name} in a block" if inblock
              edits << [node, :call]
              args.each do |a|
                why = scan(a, c, inblock)
                return why if why
              end
              return nil
            end
          elsif recv.is_a?(Prism::ConstantReadNode) || recv.is_a?(Prism::ConstantPathNode)
            return "a call of #{recv.slice}.#{name} on a value of the program" unless native_args?(node, c)
          elsif !native?(node, c)
            return "a call of #{name} with a block on a value of the program" if node.block
            return "a call of #{name}&. on a value of the program" if node.safe_navigation?
            return "a call of #{name} on a value of the program in a block" if inblock
            edits << [node, :send]
            ([recv] + args).each do |a|
              why = scan(a, c, inblock)
              return why if why
            end
            return nil
          end
        end
        node.compact_child_nodes.each do |x|
          why = scan(x, c, inblock)
          return why if why
        end
        nil
      end

      # whether the call n on a value stays in the variant. With by, a
      # call of a variant of the unit answers the type of its row.
      def native?(n, c, by = nil)
        r = klass(n.receiver, c, by)
        name = n.name.to_s
        return false if !r || @program.include?(name) || !native_args?(n, c, by)
        return !kernel_call(n, c, by).nil? if r.is_a?(String)
        r == :scalar ? SCALAR.include?(name) : CONTAINER.include?(name)
      end

      # the klass of a value of the RBS type t
      def kind_klass(t)
        return :scalar if KINDS.include?(t)
        return :container if t.start_with?("Array[", "Hash[")
        t if @kclasses.include?(t)
      end

      # [argc, ret] of the method of the interface of the kernel that the
      # call n runs: on an object of a class of the kernel, or on the class
      def kernel_call(n, c, by = nil)
        # the thunk of the table of the kernel passes no block
        return nil if @kmethods.empty? || !n.receiver || n.block
        argc = (n.arguments&.arguments || []).size
        key =
          if n.receiver.is_a?(Prism::ConstantReadNode) || n.receiver.is_a?(Prism::ConstantPathNode)
            "#{n.receiver.slice.delete_prefix('::')}.#{n.name}"
          elsif (r = klass(n.receiver, c, by)).is_a?(String)
            "#{r}##{n.name}"
          end
        m = key && @kmethods[key]
        m && m[0] == argc && native_args?(n, c, by) ? m : nil
      end

      # The callee of each call of a const (Const.m) in the unit: a method
      # of the unit with one variant and the count of the call, which does
      # not need self. A caller of anything else leaves, and the check
      # repeats until no caller leaves. A call with no receiver goes to
      # the interpreter when it has no callee. framed gets the methods that
      # call the interpreter: a variant calls none of them, so that each
      # call of the interpreter is in the frame of its method.
      def resolve(cands)
        loop do
          # by identity: a Cand changes as the unit is made
          @framed = Set.new.compare_by_identity
          loop do
            by = by_of(cands)
            f = Set.new(cands.select { |c| framed_of?(by, c) }).compare_by_identity
            break if f.size == @framed.size
            @framed = f
          end
          by = by_of(cands)
          bad = cands.select do |c|
            c.why = nil
            c.edits.any? do |call, kind|
              next false unless kind == :call && call.receiver.is_a?(Prism::ConstantReadNode)
              callee = callee_of(by, c, call)
              ok = callee && !self_of?(callee)
              c.why = "it calls #{call.receiver.name}.#{call.name}, which is not in the unit with one variant" unless ok
              !ok
            end
          end
          return if bad.empty?
          bad.each { |c| @left_out << [c.m, c.why] }
          cands.replace(cands - bad)
        end
      end

      def framed_of?(by, c)
        c.block || c.edits.any? { |n, k| (k == :send && !native?(n, c, by)) || (k == :call && !callee_of(by, c, n)) }
      end

      def by_of(cands)
        cands.to_h { |c| [[c.m["owner"], c.m["singleton"], c.m["name"]], c] }
      end

      # whether the body of c reads self
      def self_of?(c)
        c.edits.any? { |n, k| k != :yield && (k != :call || !n.receiver.is_a?(Prism::ConstantReadNode)) }
      end

      # The variant that a call runs, or nil: a method of the unit with one
      # variant and the count of the call, with no frame, and arguments of
      # builtin values. A call on self runs one only from a def of the top
      # level or of a module.
      def callee_of(by, c, call)
        n = (call.arguments&.arguments || []).size
        callee =
          if call.receiver.is_a?(Prism::ConstantReadNode)
            by[[call.receiver.name.to_s, true, call.name.to_s]]
          elsif c.m["owner"] == "Object" && !c.m["singleton"]
            by[["Object", false, call.name.to_s]]
          elsif c.m["singleton"] && c.m["module"]
            by[[c.m["owner"], true, call.name.to_s]] || by[["Object", false, call.name.to_s]]
          end
        return nil unless callee && callee.rows.size == 1 && callee.rows[0]["args"].size == n
        return nil if @framed.include?(callee) || !native_args?(call, c)
        callee
      end

      def variant(c, i)
        "j#{c.index + i}_#{c.m['name'].gsub('?', '_p').gsub('!', '_b').gsub(/\W/, '_')}"
      end

      def source(cands)
        by = by_of(cands)
        kernel = File.join(@kernel, "fluxpinel")
        out = +"# The native variants of the methods of a profile (lib/fluxpinel/xpin/jit.rb).\n"
        out << "require_relative #{relative(kernel, @work).inspect}\n\nmodule FxJit\n"
        table = +""
        @lines = {}
        cands.each do |c|
          deps = c.edits.filter_map { |n, k| k == :call && callee_of(by, c, n)&.index }.uniq
          body = text(c, c.def.body.location.start_offset, c.def.body.location.end_offset, by)
          params = ["__self", *(c.def.parameters ? c.def.parameters.requireds.map { |p| p.name.to_s } : [])]
          c.rows.each_with_index do |r, i|
            ret = ARG_KINDS.include?(r["ret"]) || @kclasses.include?(r["ret"]) ? r["ret"] : "untyped"
            first = out.count("\n") + 1
            out << "  # #{File.basename(c.m['file'])}:#{c.m['line']} #{c.m['name']}\n"
            out << "  #: (#{['untyped', *r['args']].join(', ')}) -> #{ret}\n"
            out << "  def self.#{variant(c, i)}(#{params.join(', ')})\n    #{body.gsub("\n", "\n    ")}\n  end\n"
            (first..out.count("\n")).each { |n| @lines[n] = c }
            table << [c.m["file"], c.m["line"], c.m["name"], c.m["owner"], c.m["singleton"] ? 1 : 0,
                      variant(c, i), r["args"].join(","), deps.join(","), Jit.fnv(c.def.slice), c.block ? 1 : 0,
                      @framed.include?(c) ? 1 : 0].join("\t") << "\n"
          end
        end
        out << "\n  def self.jit_table = #{table.inspect}\nend\n"
      end

      # the text of the source from s to e, with each edit of c written
      # otherwise (Cand)
      def text(c, s, e, by, skip = nil)
        inside = c.edits.select { |n, _| !n.equal?(skip) && n.location.start_offset >= s && n.location.end_offset <= e }
        outer = inside.reject do |n, _|
          inside.any? { |o, _| o != n && o.location.start_offset <= n.location.start_offset && o.location.end_offset >= n.location.end_offset }
        end
        out = +""
        at = s
        outer.sort_by { |n, _| n.location.start_offset }.each do |n, kind|
          out << c.src.byteslice(at, n.location.start_offset - at)
          out << edit(c, n, kind, by)
          at = n.location.end_offset
        end
        out << c.src.byteslice(at, e - at)
        out.force_encoding(Encoding::UTF_8)
      end

      def sub(c, node, by) = text(c, node.location.start_offset, node.location.end_offset, by)

      def edit(c, n, kind, by)
        case kind
        when :self then "__self"
        when :yield
          "(Fluxpinel.jit_at(#{n.location.start_offset}); #{text(c, n.location.start_offset, n.location.end_offset, by, n)})"
        when :ivar then ivar(c, n, by)
        when :send
          return text(c, n.location.start_offset, n.location.end_offset, by, n) if native?(n, c, by)
          args = (n.arguments&.arguments || []).map { |a| sub(c, a, by) }
          "Fluxpinel.jit_send(#{sub(c, n.receiver, by)}, #{n.name.to_s.inspect}, [#{args.join(', ')}], " \
            "#{n.location.start_offset})"
        else
          args = (n.arguments&.arguments || []).map { |a| sub(c, a, by) }
          callee = callee_of(by, c, n)
          unless callee
            return "Fluxpinel.jit_self(__self, #{n.name.to_s.inspect}, [#{args.join(', ')}], " \
                   "#{n.location.start_offset}, #{n.variable_call? ? 1 : 0})"
          end
          me = n.receiver.is_a?(Prism::ConstantReadNode) ? "nil" : "__self"
          row = (@base * 65536) + callee.index
          "(Fluxpinel.jit_ok(#{row}) != 0 ? FxJit.#{variant(callee, 0)}(#{[me, *args].join(', ')}) : " \
            "Fluxpinel.jit_call(#{row}, #{me}, [#{args.join(', ')}], #{(@base * 65536) + c.index}, __self, " \
            "#{n.location.start_offset}))"
        end
      end

      def ivar(c, n, by)
        name = n.name.to_s.inspect
        get = "Fluxpinel.jit_ivar(__self, #{name})"
        set = ->(v) { "Fluxpinel.jit_ivar_set(__self, #{name}, (#{v}))" }
        case n
        when Prism::InstanceVariableReadNode then get
        when Prism::InstanceVariableWriteNode then set.(sub(c, n.value, by))
        when Prism::InstanceVariableOperatorWriteNode
          set.("Fluxpinel.jit_send(#{get}, #{n.binary_operator.to_s.inspect}, [#{sub(c, n.value, by)}], " \
               "#{n.location.start_offset})")
        when Prism::InstanceVariableOrWriteNode then "(#{get} || #{set.(sub(c, n.value, by))})"
        else "(#{get} && #{set.(sub(c, n.value, by))})"
        end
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
        by = by_of(cands)
        all = [c]
        all.each { |x| x.edits.each { |n, k| k == :call && (d = callee_of(by, x, n)) && !all.include?(d) && all << d } }
        all.each_with_index.reduce(0) { |n, (x, _)| x.index = n; n + x.rows.size }
        all
      end

      # a unit with the interface of the kernel: only FxJit has a table, as
      # spinel adds no method to a class of another unit
      def uses
        @iface ? ["--use", @iface, "--ext-class", "FxJit"] : ["--ext-class", "all"]
      end

      def why_of(out)
        out.lines.map(&:strip).reject(&:empty?).first.to_s[0, 200]
      end

      def spinel(file)
        c = File.join(@work, "jit_check.c")
        mode = @base.positive? ? ["--unit", "fxjit#{@base}", "--unit-base", @base.to_s, *uses]
                               : ["--ext-init", "fx_kernel_init", "--ext-class", "all"]
        out, st = Open3.capture2e(@spinel, file, "-c", "-o", c, "--force", "--int-overflow", @overflow, *mode)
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
