require "../../../spec_helper"

describe Crystal::Command do
  describe ".coverage_summary" do
    it "counts line and branch records rather than the totals of each file" do
      lcov = IO::Memory.new <<-LCOV
        SF:/src/foo.cr
        DA:1,3
        DA:2,0
        DA:3,10
        BRDA:2,0,0,1
        BRDA:2,0,1,0
        BRDA:3,0,0,-
        BRDA:3,0,1,20
        LF:6
        LH:5
        end_of_record
        LCOV

      Crystal::Command.coverage_summary(lcov).should eq("Coverage: 66.67% of 3 lines, 50.0% of 4 branches (reports in coverage/)")
    end

    it "summarizes a report without lines" do
      Crystal::Command.coverage_summary(IO::Memory.new).should eq("Coverage: - of 0 lines, - of 0 branches (reports in coverage/)")
    end
  end
end
