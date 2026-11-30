require "./codegen"
require "./coverage_mapping"

class Crystal::CodeGenVisitor
  # Coverage functions of typed def instances, named like their LLVM
  # functions. A body is either codegen'd once as an LLVM function or inlined
  # at each call site (defs that yield, trivial getters), so the counters of
  # a function can be incremented from any LLVM function and module.
  @coverage_functions = Hash(Def, CoverageFunction?).new.compare_by_identity
  @coverage_initializer_functions = Hash(ASTNode, CoverageFunction?).new.compare_by_identity
  @coverage_function_names = Set(String).new
  @coverage_def_locations = Set({String, Int32, Int32}).new
  @coverage_functions_by_module = {} of LLVM::Module => Set(CoverageFunction)
  @coverage_node_counters = CoverageNodeCounters.new

  # Counts an execution of *target_def*'s body, if coverage instrumentation
  # is enabled. *mangled_name* identifies the typed def instance.
  def emit_def_coverage_counter(target_def : Def, mangled_name : String)
    return unless @coverage
    return unless function = coverage_function(target_def, mangled_name)

    emit_coverage_counter(function, 0)
  end

  private def coverage_function(target_def, mangled_name) : CoverageFunction?
    @coverage_functions.put_if_absent(target_def) do
      next unless coverable_def?(target_def)

      location = target_def.location.not_nil!
      source_filename = location.expanded_location.not_nil!.filename.as(String)
      next unless instrument_coverage?(source_filename)

      # Typed defs that differ only in the type of their block have the
      # same name, but not necessarily the same counters
      function = CoverageFunction.new(unique_coverage_function_name(mangled_name), source_filename)
      CoverageRegionBuilder.new(function, @coverage_node_counters, coverage_source_lines(function.filename)).build_def(target_def)
      @coverage_def_locations << coverage_location_key(location) if location.filename.is_a?(String)
      function
    end
  end

  # Counts an execution of the initializer of a constant or class variable
  # named *name*, whose source starts at *location* and ends with *value*.
  def emit_initializer_coverage_counter(name : String, location : Location?, value : ASTNode)
    initializer_function = @coverage_initializer_functions.put_if_absent(value) do
      # A declaration expanded from a macro maps to the macro call
      location = location.try(&.expanded_location)
      next unless location && (filename = location.filename).is_a?(String)
      next unless instrument_coverage?(filename)

      function = CoverageFunction.new(unique_coverage_function_name("#{name} initializer"), filename)
      CoverageRegionBuilder.new(function, @coverage_node_counters, coverage_source_lines(function.filename)).build_initializer(location, value)

      # A value expanded from a macro has no source to map
      function unless function.regions.empty?
    end

    emit_coverage_counter(initializer_function, 0) if initializer_function
  end

  private def unique_coverage_function_name(name)
    unique_name = name
    suffix = 1
    until @coverage_function_names.add?(unique_name)
      suffix += 1
      unique_name = "#{name} (#{suffix})"
    end
    unique_name
  end

  # Builds the coverage functions of each file's top-level code in the
  # program *node*.
  private def build_top_level_coverage(node)
    statements_by_file = {} of String => Array(ASTNode)
    collect_top_level_statements(node, statements_by_file)

    statements_by_file.each do |filename, statements|
      next unless instrument_coverage?(filename)

      function = CoverageFunction.new("__crystal_main #{filename}", filename)
      CoverageRegionBuilder.new(function, @coverage_node_counters, coverage_source_lines(function.filename)).build_top_level(statements)
    end
  end

  private def collect_top_level_statements(node, statements_by_file)
    case node
    when Expressions
      node.expressions.each { |exp| collect_top_level_statements(exp, statements_by_file) }
    when FileNode
      collect_top_level_statements(node.node, statements_by_file)
    else
      if filename = node.location.try(&.filename).as?(String)
        (statements_by_file[filename] ||= [] of ASTNode) << node
      end
    end
  end

  private def emit_coverage_entry_counter(node)
    if entry = @coverage_node_counters.entry[node]?
      emit_coverage_counter(*entry)
    end
  end

  private def emit_coverage_continuation_counter(node)
    if entry = @coverage_node_counters.continuation[node]?
      emit_coverage_counter(*entry)
    end
  end

  # Counts the condition of *node* being false.
  def emit_coverage_loop_exit_counter(node : While)
    if entry = @coverage_node_counters.loop_exit[node]?
      emit_coverage_counter(*entry)
    end
  end

  # The lines of each source file, read from disk like error messages do.
  @coverage_source_lines = {} of String => Array(String)?

  private def coverage_source_lines(filename : String) : Array(String)?
    @coverage_source_lines.put_if_absent(filename) do
      File.read_lines(filename) if File.file?(filename)
    rescue IO::Error
      nil
    end
  end

  # Whether the filter selects each file, cached because every def is checked
  @coverage_instrumented_files = {} of String => Bool

  private def instrument_coverage?(filename : String) : Bool
    return true unless coverage_filter = @coverage_filter

    @coverage_instrumented_files.put_if_absent(filename) { coverage_filter.match?(filename) }
  end

  private def coverable_def?(a_def)
    # The `new` expanded from an `initialize` maps to the same source, which
    # its call to `initialize` already counts
    return false if a_def.new?

    # Primitives have no source body
    return false if a_def.body.is_a?(Primitive)

    # Defs expanded from macros map to the macro call
    return false unless location = a_def.location
    location.filename.is_a?(String) ? !!a_def.end_location : !!location.expanded_location
  end

  private def emit_coverage_counter(function : CoverageFunction, index : Int32)
    (@coverage_functions_by_module[@llvm_mod] ||= Set(CoverageFunction).new) << function

    counters = coverage_counters_var(@llvm_mod, function)
    counter = gep(llvm_context.int64.array(function.num_counters), counters, 0, index)
    store builder.add(load(llvm_context.int64, counter), int64(1)), counter
  end

  # The counters of *function*. `emit_coverage_data` defines them in the main
  # module, the other modules only declare them. They're named after the
  # hash of the function's name, which is shorter.
  private def coverage_counters_var(llvm_mod : LLVM::Module, function : CoverageFunction)
    name = "__crystal_coverage_counters_#{function.name_hash.to_s(16)}"
    llvm_mod.globals[name]? || llvm_mod.globals.add(llvm_mod.context.int64.array(function.num_counters), name)
  end

  # Emits, in the main module, the counters of the functions that the
  # program increments, the profile that the runtime writes from them at exit
  # (see `src/crystal/coverage.cr`), and the coverage mapping of these
  # functions and of the unused ones.
  def emit_coverage_data
    # `llvm-cov` can't handle functions without regions
    used_functions = collect_used_coverage_functions.reject(&.regions.empty?)
    functions = used_functions + collect_unused_coverage_functions.reject(&.regions.empty?)

    names, name_offsets = CoverageMapping.encode_names(functions.map(&.name))
    names_var = @main_mod.globals.add(@main_mod.context.int8.array(names.size), "__llvm_prf_nm")
    names_var.linkage = LLVM::Linkage::Private
    names_var.global_constant = true
    names_var.initializer = @main_mod.context.const_bytes(names)
    names_var.section = profile_names_section

    emit_coverage_profile(@main_mod, used_functions, names_var, name_offsets)
    emit_coverage_mapping(@main_mod, functions, names_var) unless functions.empty?
  end

  # Returns the functions whose counters the program increments. The code
  # that increments them may have been removed, such as a class variable
  # initializer that turned out to be a constant.
  private def collect_used_coverage_functions
    used_functions = Set(CoverageFunction).new
    @coverage_functions_by_module.each do |llvm_mod, functions|
      functions.each do |function|
        used_functions << function unless coverage_counters_var(llvm_mod, function).use_empty?
      end
    end
    used_functions.to_a
  end

  # Defines the counters of *functions*, and `__crystal_coverage_profile`,
  # which returns their names, hashes and counters to the runtime.
  private def emit_coverage_profile(llvm_mod, functions, names_var, name_offsets)
    llvm_context = llvm_mod.context
    int64 = llvm_context.int64
    function_type = llvm_context.struct([int64, int64, int64, llvm_context.void_pointer, int64])

    records = functions.map_with_index do |function, index|
      counters = coverage_counters_var(llvm_mod, function)
      counters.initializer = int64.array(function.num_counters).null

      llvm_context.const_struct([
        int64.const_int(name_offsets[index]),
        int64.const_int(function.name.bytesize),
        int64.const_int(function.structural_hash),
        counters,
        int64.const_int(function.num_counters),
      ])
    end

    functions_var = llvm_mod.globals.add(function_type.array(records.size), "__crystal_coverage_functions")
    functions_var.linkage = LLVM::Linkage::Private
    functions_var.global_constant = true
    functions_var.initializer = function_type.const_array(records)

    profile_var = llvm_mod.globals.add(llvm_context.struct([llvm_context.void_pointer, llvm_context.void_pointer, int64]), "__crystal_coverage_profile_data")
    profile_var.linkage = LLVM::Linkage::Private
    profile_var.global_constant = true
    profile_var.initializer = llvm_context.const_struct([names_var, functions_var, int64.const_int(records.size)])

    # The runtime declares this function if it's required
    profile_fun = llvm_mod.functions["__crystal_coverage_profile"]? ||
                  llvm_mod.functions.add("__crystal_coverage_profile", LLVM::Type.function([] of LLVM::Type, llvm_context.void_pointer))
    builder = llvm_mod.new_builder
    builder.position_at_end profile_fun.basic_blocks.append("entry")
    builder.ret profile_var
  end

  private def collect_unused_coverage_functions
    used_locations = @coverage_def_locations.dup
    unused_functions = [] of CoverageFunction
    collect_unused_coverage_functions(@program, used_locations, unused_functions)
    unused_functions
  end

  private def collect_unused_coverage_functions(type, used_locations, unused_functions)
    if type.is_a?(ModuleType)
      type.defs.try &.each_value do |defs_with_metadata|
        defs_with_metadata.each do |def_with_metadata|
          a_def = def_with_metadata.def
          while a_def
            add_unused_coverage_function(a_def, used_locations, unused_functions)
            a_def = a_def.previous.try(&.def)
          end
        end
      end
    end

    type.types?.try &.each_value do |inner_type|
      collect_unused_coverage_functions(inner_type, used_locations, unused_functions)
    end

    if (metaclass = type.metaclass) != type
      collect_unused_coverage_functions(metaclass, used_locations, unused_functions)
    end
  end

  private def add_unused_coverage_function(a_def, used_locations, unused_functions)
    return if a_def.abstract? || a_def.autogenerated? || a_def.is_a?(External)
    return unless coverable_def?(a_def)

    # Unused defs expanded from macros aren't reported: a macro call may
    # expand to many defs that the program isn't expected to use
    return unless a_def.location.try(&.filename).is_a?(String)

    location = a_def.location.not_nil!
    return unless instrument_coverage?(location.filename.as(String))
    return unless used_locations.add?(coverage_location_key(location))

    # Used functions are named after their LLVM functions, which start with
    # `*`, so these names can't clash with them.
    function = CoverageFunction.new("#{a_def.short_reference} at #{location}", location.filename.as(String), used: false)
    CoverageRegionBuilder.new(function, @coverage_node_counters, coverage_source_lines(function.filename)).build_unused_def(a_def)
    unused_functions << function
  end

  private def coverage_location_key(location)
    {location.filename.as(String), location.line_number, location.column_number}
  end

  # Emits the coverage mapping of *functions*, whose names are in
  # *names_var*.
  private def emit_coverage_mapping(llvm_mod, functions, names_var)
    filenames = [Dir.current]
    filename_indices = {} of String => Int32
    functions.each do |function|
      function.filenames.each do |filename|
        filename_indices.put_if_absent(filename) do
          filenames << filename
          filenames.size - 1
        end
      end
    end

    encoded_filenames = CoverageMapping.encode_filenames(filenames)
    filenames_hash = CoverageMapping.md5_hash(encoded_filenames)

    used = functions.map do |function|
      emit_coverage_function_record(llvm_mod, function, function.filenames.map { |filename| filename_indices[filename] }, filenames_hash)
    end
    used << emit_coverage_filenames(llvm_mod, encoded_filenames)
    used << names_var

    used_var = llvm_mod.globals.add(llvm_mod.context.void_pointer.array(used.size), "llvm.used")
    used_var.linkage = LLVM::Linkage::Appending
    used_var.section = "llvm.metadata"
    used_var.initializer = llvm_mod.context.void_pointer.const_array(used)
  end

  private def emit_coverage_function_record(llvm_mod, function, filename_indices, filenames_hash)
    llvm_context = llvm_mod.context
    mapping = function.encode_mapping(filename_indices)
    name_hash = function.name_hash

    type = llvm_context.struct([
      llvm_context.int64, llvm_context.int32, llvm_context.int64, llvm_context.int64,
      llvm_context.int8.array(mapping.size),
    ], packed: true)

    global = llvm_mod.globals.add(type, "__covrec_#{name_hash.to_s(16).upcase}")
    global.linkage = LLVM::Linkage::Private
    global.global_constant = true
    global.initializer = llvm_context.const_struct([
      llvm_context.int64.const_int(name_hash),
      llvm_context.int32.const_int(mapping.size),
      llvm_context.int64.const_int(function.structural_hash),
      llvm_context.int64.const_int(filenames_hash),
      llvm_context.const_bytes(mapping),
    ], packed: true)
    global.section = coverage_section("covfun")
    global.alignment = 8
    global
  end

  private def emit_coverage_filenames(llvm_mod, encoded_filenames)
    llvm_context = llvm_mod.context
    int32 = llvm_context.int32
    header_type = llvm_context.struct([int32, int32, int32, int32])
    type = llvm_context.struct([header_type, llvm_context.int8.array(encoded_filenames.size)])

    global = llvm_mod.globals.add(type, "__llvm_coverage_mapping")
    global.linkage = LLVM::Linkage::Private
    global.global_constant = true
    global.initializer = llvm_context.const_struct([
      # function records count and mapping size are always 0: function
      # records are stored in the covfun section
      llvm_context.const_struct([
        int32.const_int(0),
        int32.const_int(encoded_filenames.size),
        int32.const_int(0),
        int32.const_int(CoverageMapping::VERSION),
      ]),
      llvm_context.const_bytes(encoded_filenames),
    ])
    global.section = coverage_section("covmap")
    global.alignment = 8
    global
  end

  private def coverage_section(name)
    if @program.codegen_target.macos?
      "__LLVM_COV,__llvm_#{name}"
    elsif @program.codegen_target.win32?
      ".l#{name}$M"
    else
      "__llvm_#{name}"
    end
  end

  # The section that `llvm-cov` reads function names from.
  private def profile_names_section
    if @program.codegen_target.macos?
      "__DATA,__llvm_prf_names"
    elsif @program.codegen_target.win32?
      ".lprfn$M"
    else
      "__llvm_prf_names"
    end
  end
end
