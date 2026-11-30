require "../../spec_helper"

private def codegen_coverage(code, coverage_filter = nil)
  {% if LibLLVM::IS_LT_150 %}
    pending! "--coverage requires LLVM 15 or a later version"
  {% end %}

  codegen(code, single_module: true, coverage: true, coverage_filter: coverage_filter).to_s
end

private def counters_of(name)
  "@__crystal_coverage_counters_#{Crystal::CoverageMapping.md5_hash(name).to_s(16)}"
end

# Returns how many times the IR increments the counter at *index* of the
# coverage function named *name*. LLVM folds the address of the first
# counter to the counters array itself.
private def increments_of(ir, name, index = 0)
  counters = Regex.escape(counters_of(name))
  counter = index == 0 ? counters : "getelementptr inbounds[^(]*\\(\\[\\d+ x i64\\], ptr #{counters}, i32 0, i32 #{index}\\)"
  ir.scan(/store i64 %\d+, ptr #{counter},/).size
end

# The sections that `llvm-cov` reads, for the host's object file format
private def coverage_section(name)
  {% if flag?(:darwin) %}
    %(section "__LLVM_COV,__llvm_#{name}")
  {% elsif flag?(:win32) %}
    %(section ".l#{name}$M")
  {% else %}
    %(section "__llvm_#{name}")
  {% end %}
end

private def profile_names_section
  {% if flag?(:darwin) %}
    %(section "__DATA,__llvm_prf_names")
  {% elsif flag?(:win32) %}
    %(section ".lprfn$M")
  {% else %}
    %(section "__llvm_prf_names")
  {% end %}
end

describe "Code gen: coverage" do
  it "counts executions of a def" do
    ir = codegen_coverage <<-CRYSTAL
      def foo(x)
        x &+ 1
      end

      foo(1)
      CRYSTAL

    increments_of(ir, "*foo<Int32>:Int32").should eq(1)
    ir.should contain(%(#{counters_of("*foo<Int32>:Int32")} = global [1 x i64] zeroinitializer))
    ir.should match(/@__covrec_[0-9A-F]+ = private constant .* #{Regex.escape(coverage_section("covfun"))}, align 8/)
    ir.should match(/@__llvm_coverage_mapping = private constant .* #{Regex.escape(coverage_section("covmap"))}, align 8/)
    ir.should match(/@__llvm_prf_nm = private constant .*\*foo<Int32>:Int32.* #{Regex.escape(profile_names_section)}/)
    ir.should contain(%(@llvm.used = appending global))
    ir.should contain("ptr @__crystal_coverage_profile() {")
  end

  it "counts executions of a def inlined at its call site" do
    ir = codegen_coverage <<-CRYSTAL
      def foo(&)
        yield
      end

      class Foo
        def initialize(@x : Int32)
        end

        def x
          @x
        end
      end

      foo { }
      Foo.new(1).x
      CRYSTAL

    increments_of(ir, "*foo:Nil").should eq(1)
    increments_of(ir, "*Foo#x:Int32").should eq(1)
  end

  it "doesn't count the new expanded from initialize" do
    ir = codegen_coverage <<-CRYSTAL
      class Foo
        def initialize(@x : Int32)
        end
      end

      Foo.new(1)
      CRYSTAL

    increments_of(ir, "*Foo#initialize<Int32>:Int32").should eq(1)
    ir.should_not contain(counters_of("*Foo::new"))
  end

  it "counts branches whose type checks are folded into literals" do
    # The then branch of the `||` repeats `x.nil?`, which is true there.
    # `bar`'s check is also true. Each must be its own node to keep its own
    # counter.
    ir = codegen_coverage <<-CRYSTAL
      def foo(x : Int32?)
        x.nil? || x > 0
      end

      def bar(y : Int32)
        y.is_a?(Int32)
      end

      foo(1.as(Int32?))
      a = bar(1)
      CRYSTAL

    increments_of(ir, "*foo<(Int32 | Nil)>:Bool", index: 1).should eq(1)
  end

  it "counts instance variable initializers" do
    ir = codegen_coverage <<-CRYSTAL
      def one
        1
      end

      class Foo
        @x : Int32 = one
      end

      Foo.new
      CRYSTAL

    increments_of(ir, "Foo@x initializer").should eq(1)
  end

  it "counts constant initializers expanded from macros" do
    ir = codegen_coverage <<-CRYSTAL
      class Foo
        def initialize(@x : Int32)
        end
      end

      FOO = {{ "Foo.new(1)".id }}
      FOO
      CRYSTAL

    increments_of(ir, "FOO initializer").should eq(1)
  end

  it "counts defs expanded from macros" do
    ir = codegen_coverage <<-CRYSTAL
      macro def_foo
        def foo(x)
          x &+ 1
        end
      end

      def_foo
      foo(1)
      CRYSTAL

    increments_of(ir, "*foo<Int32>:Int32").should eq(1)
  end

  it "doesn't instrument code that the filter excludes" do
    ir = codegen_coverage <<-CRYSTAL, Crystal::PathFilter.new(excludes: [__FILE__])
      def foo(x)
        x &+ 1
      end

      def bar(x)
      end

      FOO = foo(1)
      foo(FOO)
      CRYSTAL

    ir.should_not contain("__crystal_coverage_counters")
    ir.should_not contain("__covrec_")
  end

  it "maps defs that are never called" do
    ir = codegen_coverage <<-CRYSTAL
      def foo(x)
        x
      end
      CRYSTAL

    ir.should match(/@__llvm_prf_nm = private constant .*::foo at #{Regex.escape(__FILE__)}/)
    ir.should_not contain(counters_of("::foo"))
    ir.should match(/@__covrec_[0-9A-F]+ = private constant/)
  end
end
