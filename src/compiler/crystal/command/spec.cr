# Implementation of the `crystal spec` command
#
# This ends up compiling and running some or all files
# inside the `spec` directory of the current project, passing
# `--location file:line` if line numbers were specified.
#
# The spec framework is chosen by the files inside the `spec`
# directory, which usually is just `require "spec"` but could
# be anything else (for example the `minitest` shard).

# Gain access to OptionParser for spec runner to include it in the usage
# instructions.
require "spec/cli"

class Crystal::Command
  private def spec
    compiler = new_compiler
    link_flags = [] of String
    parse_with_crystal_opts do |opts|
      opts.banner = "Usage: crystal spec [options] [files] [-- runtime_options]\n\nOptions:"
      setup_simple_compiler_options compiler, opts

      opts.on("-h", "--help", "Show this message") do
        puts opts
        puts

        # Short flag `-p` might collied with the same parser flag (short for `--progress`),
        # so we don't show it here. It still works when passed as an explicit argument to the
        # runner process (e.g. `crystal spec -- -p`).
        runtime_options = Spec::CLI.new.build_option_parser(without_p: true)
        runtime_options.banner = "Runtime options (passed to spec runner):"
        puts runtime_options
        exit
      end

      opts.on("--link-flags FLAGS", "Additional flags to pass to the linker") do |some_link_flags|
        link_flags << some_link_flags
      end
    end

    compiler.link_flags = link_flags.join(' ') unless link_flags.empty?

    # Assume spec files end with ".cr" and optionally with a colon and a number
    # (for the target line number), or is a directory. Everything else is an option we forward.
    filenames = options.select do |option|
      option.matches?(/\.cr(\:\d+)?\Z/) || Dir.exists?(option)
    end
    options.reject! { |option| filenames.includes?(option) }

    locations = [] of {String, String}

    if filenames.empty?
      target_filenames = Dir["spec/**/*_spec.cr"]
    else
      target_filenames = [] of String
      filenames.each do |filename|
        if filename =~ /\A(.+?)\:(\d+)\Z/
          file, line = $1, $2
          unless File.file?(file)
            abort! "'#{file}' is not a file", :USAGE_ERROR
          end
          target_filenames << file
          locations << {file, line}
        else
          if Dir.exists?(filename)
            filename = ::Path[filename].to_posix
            target_filenames.concat Dir["#{filename}/**/*_spec.cr"]
          elsif File.file?(filename)
            target_filenames << filename
          else
            abort! "'#{filename}' is not a file", :USAGE_ERROR
          end
        end
      end
    end

    if target_filenames.size == 1
      if locations.size == 1
        # This is in case other spec runners use `-l`, we keep compatibility
        options << "-l" << locations.first[1]
      end
    else
      locations.each do |(file, line)|
        options << "--location" << "#{file}:#{line}"
      end
    end

    unless @color
      options << "--no-color"
    end

    source_filename = File.expand_path("spec")

    source = target_filenames.join('\n') do |filename|
      %(require "./#{::Path[filename].relative_to(Dir.current).to_posix.to_s.inspect_unquoted}")
    end
    sources = [Compiler::Source.new(source_filename, source)]

    output_filename = Crystal.temp_executable "spec"

    ENV["CRYSTAL_SPEC_COMPILER_BIN"] ||= if crystal_exec_path = ENV["CRYSTAL_EXEC_PATH"]?
                                           File.join(crystal_exec_path, "crystal")
                                         else
                                           Process.executable_path
                                         end

    if compiler.coverage?
      spec_with_coverage compiler, sources, output_filename, options
    else
      compiler.compile sources, output_filename
      report_warnings
      execute output_filename, options, compiler, error_on_exit: warnings_fail_on_exit?
    end
  end

  private COVERAGE_DIR = "coverage"

  # Runs the specs, then writes the line and branch coverage of the run to
  # `coverage/lcov.info`, and the macro coverage of the compilation to
  # `coverage/macro_coverage.codecov.json`.
  private def spec_with_coverage(compiler, sources, output_filename, options)
    llvm_profdata = find_llvm_tool("llvm-profdata", "LLVM_PROFDATA")
    llvm_cov = find_llvm_tool("llvm-cov", "LLVM_COV")

    macro_coverage = MacroCoverageProcessor.new
    coverage_filter = compiler.coverage_filter
    macro_coverage.includes.concat coverage_filter.includes
    macro_coverage.excludes.concat coverage_filter.excludes
    compiler.compile_configure_program(sources, output_filename) do |program|
      macro_coverage.configure program
    end
    report_warnings

    # Each process writes its own profile, in case the specs fork
    profiles_dir = "#{output_filename}.profiles"
    FileUtils.rm_rf profiles_dir
    Dir.mkdir_p profiles_dir
    env = {"LLVM_PROFILE_FILE" => File.join(profiles_dir, "%p.proftext")}

    execute output_filename, options, compiler, error_on_exit: warnings_fail_on_exit?, env: env do
      Dir.mkdir_p COVERAGE_DIR
      File.open(File.join(COVERAGE_DIR, "macro_coverage.codecov.json"), "w") do |file|
        macro_coverage.compute_coverage
        macro_coverage.write_output file
      end

      # The specs write their profile at exit, unless they crash
      profiles = Dir.children(profiles_dir).map { |name| File.join(profiles_dir, name) }
      if profiles.empty?
        STDERR.puts "Warning: the specs didn't write a coverage profile"
        next
      end

      profdata = File.join(profiles_dir, "merged.profdata")
      run_llvm_tool llvm_profdata, ["merge", "-o", profdata] + profiles
      lcov_filename = File.join(COVERAGE_DIR, "lcov.info")
      File.open(lcov_filename, "w") do |file|
        run_llvm_tool llvm_cov, ["export", output_filename, "-instr-profile=#{profdata}", "-format=lcov"], file
      end

      puts File.open(lcov_filename) { |file| Command.coverage_summary(file) }
    ensure
      FileUtils.rm_rf profiles_dir
    end
  end

  # Returns the path of the LLVM tool *name*: the value of the environment
  # variable *env_var*, the executable in `PATH`, or Xcode's on macOS.
  private def find_llvm_tool(name, env_var) : String
    if env_path = ENV[env_var]?.presence
      return Process.find_executable(env_path) || raise CompilerError.new("#{env_var} is set to `#{env_path}`, which isn't an executable", :FAILURE)
    end

    path = Process.find_executable(name)

    {% if flag?(:darwin) %}
      if !path && Process.find_executable("xcrun")
        output = IO::Memory.new
        path = output.to_s.strip if Process.run("xcrun", ["--find", name], output: output).success?
      end
    {% end %}

    path || raise CompilerError.new("`crystal spec --coverage` requires `#{name}` of LLVM 13 or a later version. Add it to PATH or set #{env_var} to its path.", :FAILURE)
  end

  private def run_llvm_tool(path, args, output : IO? = nil) : Nil
    status = Process.run(path, args, output: output || Process::Redirect::Inherit, error: Process::Redirect::Inherit)
    unless status.success?
      raise CompilerError.new("Coverage report failed: `#{path}` exited with #{status}", :FAILURE)
    end
  rescue ex : IO::Error
    raise CompilerError.new("Coverage report failed: can't run `#{path}`: #{ex.message}", :FAILURE)
  end

  # :nodoc:
  #
  # Summarizes the line and branch coverage of the LCOV report *lcov*.
  #
  # The totals that `llvm-cov` writes for each file add up the lines of each
  # function, so they count lines in proc literals and captured blocks twice:
  # in their own function and in the one around them. Each line and branch
  # record is counted instead.
  def self.coverage_summary(lcov : IO) : String
    lines = branches = covered_lines = covered_branches = 0
    lcov.each_line do |line|
      if line.starts_with?("DA:")
        lines += 1
        covered_lines += 1 unless line.ends_with?(",0")
      elsif line.starts_with?("BRDA:")
        branches += 1
        covered_branches += 1 unless line.ends_with?(",-") || line.ends_with?(",0")
      end
    end

    "Coverage: #{coverage_percentage(covered_lines, lines)} of #{lines} lines, " \
    "#{coverage_percentage(covered_branches, branches)} of #{branches} branches " \
    "(reports in #{COVERAGE_DIR}/)"
  end

  private def self.coverage_percentage(hit, total) : String
    total == 0 ? "-" : "#{(hit * 100.0 / total).round(2)}%"
  end
end
