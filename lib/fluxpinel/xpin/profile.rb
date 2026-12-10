# profile.rb -- xpin profile: xpin run, with the kinds of the arguments of
# each method of the program written to .fluxpinel/profile.json.
#
#   xpin profile [NAME] [-- ARG...]
#
# The program runs as `xpin run` runs it, with FLUXPINEL_PROFILE set
# (src/jit.c). The profile of the run is added to the one of the runs
# before, so more runs give more of the program. `xpin promote` reads it.

require "fileutils"
require "json"

module Fluxpinel
  module Xpin
    class Profile < Run
      FILE = ".fluxpinel/profile.json"
      # the rows of a method that the walker keeps (FX_PROF_ROWS of src/fluxpinel.h)
      ROWS = 8

      def run(args)
        @file = File.join(@root, FILE)
        @part = "#{@file}.#{Process.pid}"
        FileUtils.mkdir_p(File.dirname(@file))
        super
      end

      # The profile of a, with the one of b added. A method is the same
      # method in both when its file, its line and its name are.
      def self.merge(a, b)
        methods = {}
        [a, b].each do |profile|
          profile.fetch("methods").each do |m|
            key = [m["file"], m["line"], m["name"]]
            had = methods[key]
            unless had
              methods[key] = m.merge("rows" => m["rows"].map(&:dup))
              next
            end
            had["calls"] += m["calls"]
            had["varied"] ||= m["varied"]
            m["rows"].each do |row|
              same = had["rows"].find { |r| r["args"] == row["args"] }
              if same.nil?
                had["rows"] << row.dup
              else
                same["count"] += row["count"]
                same["ret"] = "(other)" if same["ret"] && row["ret"] && same["ret"] != row["ret"]
                same["ret"] ||= row["ret"]
              end
            end
            had["rows"].sort_by! { |r| -r["count"] }
            if had["rows"].size > ROWS
              had["varied"] = true
              had["rows"] = had["rows"].first(ROWS)
            end
          end
        end
        { "version" => 1, "methods" => methods.values.sort_by { |m| -m["calls"] } }
      end

      def self.read(file)
        JSON.parse(File.read(file))
      rescue JSON::ParserError => e
        raise Failure, "#{file} is not a profile (#{e.message.lines.first.strip})"
      end

      private

      # A run for a profile starts no build and tells nothing of the
      # binary: `xpin build` reads the profile when it is done.
      def background; end

      def notice(_text); end

      # The program runs as a child, and its profile is added to the file
      # when it ends. The status is that of the program.
      def start(cmd)
        $stdout.flush
        $stderr.flush
        system({ "FLUXPINEL_PROFILE" => @part }, *cmd)
        status = $?.exitstatus || 1
        if File.file?(@part)
          part = Profile.read(@part)
          File.delete(@part)
          all = File.file?(@file) ? Profile.merge(Profile.read(@file), part) : Profile.merge({ "methods" => [] }, part)
          File.write(@file, JSON.pretty_generate(all) + "\n")
          $stderr.puts "#{@prog}: #{all['methods'].size} methods in #{FILE}"
        end
        exit status
      end
    end
  end
end
