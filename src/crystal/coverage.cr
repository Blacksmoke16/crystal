# The execution counts of the code that the compiler instruments with
# `--coverage`, which it describes with `__crystal_coverage_profile`.
lib LibCrystalCoverage
  struct Function
    # The function's name, in `Profile#names`.
    name_offset : UInt64
    name_size : UInt64
    # Identifies the layout of the function's counters.
    hash : UInt64
    counters : UInt64*
    num_counters : UInt64
  end

  struct Profile
    names : UInt8*
    functions : Function*
    num_functions : UInt64
  end

  fun __crystal_coverage_profile : Profile*
end

# :nodoc:
#
# Writes the execution counts of code instrumented with `--coverage` at exit,
# as a profile in LLVM's text format, which `llvm-profdata merge` reads.
module Crystal::Coverage
  # The file named by `LLVM_PROFILE_FILE`, with `%p` replaced by the process
  # ID, or `default.proftext`.
  def self.profile_path : String
    path = ENV["LLVM_PROFILE_FILE"]?.presence || "default.proftext"
    path.gsub("%p", Process.pid.to_s)
  end

  def self.write_profile(io : IO) : Nil
    profile = LibCrystalCoverage.__crystal_coverage_profile.value

    Slice.new(profile.functions, profile.num_functions).each do |function|
      io.write Slice.new(profile.names + function.name_offset, function.name_size)
      io << '\n' << function.hash << '\n' << function.num_counters << '\n'
      Slice.new(function.counters, function.num_counters).each do |count|
        io << count << '\n'
      end
      io << '\n'
    end
  end
end

at_exit do
  path = Crystal::Coverage.profile_path
  File.open(path, "w") { |file| Crystal::Coverage.write_profile(file) }
rescue ex
  # Like LLVM's profile runtime, a failure to write the profile doesn't
  # change the exit status
  STDERR.puts "Failed to write coverage profile #{path}: #{ex.message}"
end
