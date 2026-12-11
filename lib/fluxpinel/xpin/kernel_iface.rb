# kernel_iface.rb -- the interface of the classes of the kernel, for the
# units of the JIT (docs/jit.md, "The classes of the kernel").
#
# A unit of native variants calls a method of a class of the kernel with
# `spinel --use kernel.iface`: the classes get the ids that the kernel
# gives them, and a call goes to the thunk of the table of the kernel
# (fxkernel_ext_methods of src/jit.c). The kernel is the root of the
# units (--unit-root), which spinel does not compile against an interface,
# so the interface is written from what the root has:
#
# - the classes and their ids, from sp_class_to_s of the C of the kernel;
#   the module Fluxpinel has the id 0 and is left out, as each unit has
#   its own, and the interface starts at id 1 (--base 1);
# - the types of the methods, from spinel --emit-rbs;
# - only the methods of the table of --ext-class with the count of the
#   RBS, no block and no keyword, and no optional, rest or union types,
#   which an interface does not take.

require "open3"
require "fileutils"

module Fluxpinel
  module Xpin
    module KernelIface
      UNIT = "fxkernel"

      # Writes dir/kernel.rbs and dir/kernel.iface for the kernel rb, which
      # spinel compiled to the C file c. Answers the path of the interface,
      # or the reason that there is none (a String that is not a file).
      def self.write(spinel:, rb:, c:, dir:)
        names = classes(File.read(c))
        return "the kernel has no class of its own" if names.size < 2
        return "the class of id 0 of the kernel is #{names[0]}, not Fluxpinel" unless names[0] == "Fluxpinel"
        rows = rows(File.read(c))
        FileUtils.mkdir_p(dir)
        full = File.join(dir, "kernel_full.rbs")
        out, st = Open3.capture2e(spinel, rb, "--emit-rbs", "-o", full)
        return "spinel --emit-rbs: #{out.lines.first}" unless st.success?
        blocks = parse(File.read(full))
        text = (1...names.size).map { |id| block(names[id], id, blocks[names[id]], rows) }.join("\n")
        rbs = File.join(dir, "kernel.rbs")
        iface = File.join(dir, "kernel.iface")
        File.write(rbs, text)
        out, st = Open3.capture2e(spinel, "iface", rbs, "--unit", UNIT, "--base", "1", "--src", rb, "-o", iface)
        st.success? ? iface : "spinel iface: #{out.lines.first}"
      end

      # The methods of an interface: "Name#m" or "Name.m" => [argc, ret].
      def self.read(iface)
        File.read(iface).each_line.each_with_object({}) do |l, h|
          next unless (m = l.match(/\A# def (\S+?)([#.])(\S+) \((.*)\) -> (.*)\n\z/))
          args = m[4].strip.empty? ? 0 : split(m[4]).size
          h["#{m[1]}#{m[2]}#{m[3]}"] = [args, m[5].strip]
        end
      end

      # the class names of the kernel by id, from 0
      def self.classes(src)
        ids = src.scan(/case (\d+):return SPL\("([^"]*)"\)/).to_h { |i, n| [i.to_i, n] }
        (0...ids.size).take_while { |i| ids.key?(i) }.map { |i| ids[i] }
      end

      # [owner id, singleton, name] => argc of each row with no block and no keyword
      def self.rows(src)
        src.scan(/\{ \(&\("\\xff" "([^"]+)"\)\[1\]\), (-?\d+), (\d+), (\d), \w+, (\d), (\d) \}/)
           .each_with_object({}) do |(name, argc, owner, single, blk, kw), h|
          h[[owner.to_i, single == "1", name]] = argc.to_i if blk == "0" && kw == "0"
        end
      end

      # "class Name" => the lines of its methods, from --emit-rbs
      def self.parse(text)
        text.split(/\n\s*\n/).each_with_object({}) do |b, h|
          lines = b.lines.map(&:rstrip)
          next unless (m = lines.first&.match(/\A(?:class|module) ([\w:]+)/))
          h[m[1]] = lines[1..].grep(/\A  def /)
        end
      end

      def self.block(name, id, defs, rows)
        keep = (defs || []).filter_map do |d|
          m = d.match(/\A  def (self\.)?([^:\s]+): \((.*)\) -> ([^#]+?)\s*(#.*)?\z/)
          next unless m
          single = !m[1].nil?
          params = m[3].strip.empty? ? [] : split(m[3])
          types = params + [m[4]]
          next if types.any? { |t| t.match?(/[?*|{]|\A\s*\(/) }
          row = single || m[2] != "initialize" ? [id, single, m[2]] : [id, true, "new"]
          next unless rows[row] == params.size
          "  def #{m[1]}#{m[2]}: (#{params.join(', ')}) -> #{m[4]}"
        end
        "class #{name}\n#{keep.map { |l| "#{l}\n" }.join}end\n"
      end

      # the types of a list, split at the commas outside brackets
      def self.split(s)
        out = [+""]
        depth = 0
        s.each_char do |ch|
          depth += 1 if "[(".include?(ch)
          depth -= 1 if "])".include?(ch)
          if ch == "," && depth.zero? then out << +"" else out[-1] << ch end
        end
        out.map(&:strip)
      end
    end
  end
end
