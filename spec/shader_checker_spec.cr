require "./spec_helper"

describe Prism::Shader::Checker do
  it "detects instance uniform limits, mobile hazards, runtime baked branches, and duplicate helpers" do
    dup_body = <<-GD
      float shared_hash(vec2 p) {
      \treturn fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453);
      }
      GD

    s1 = <<-GD
      shader_type spatial;
      uniform sampler2D scr : hint_screen_texture;
      uniform bool use_baked_vfx_tex = false;
      #{(1..17).map { |i| "instance uniform float u_#{i} = 1.0;" }.join("\n")}
      #{dup_body}
      void fragment() {
      \tif (UV.x < 0.1) { discard; }
      \tALBEDO = vec3(shared_hash(UV));
      }
      GD

    s2 = <<-GD
      shader_type spatial;
      #{dup_body.gsub("shared_hash", "copied_hash")}
      void fragment() {
      \tALBEDO = vec3(copied_hash(UV));
      }
      GD

    m1 = Prism::Shader::Analyzer.analyze_source(s1, "a.gdshader")
    m2 = Prism::Shader::Analyzer.analyze_source(s2, "b.gdshader")

    opts = Prism::Shader::CheckOptions.new(
      profile: "mobile",
      forbid_runtime_baked_branch: true,
      forbid_duplicate_helpers: true
    )

    report = Prism::Shader::Checker.check_metrics([m1, m2], opts)
    report.passed?.should be_false
    rules = report.issues.map(&.rule)
    rules.should contain("shader.instance_uniform_limit")
    rules.should contain("shader.mobile_discard")
    rules.should contain("shader.mobile_screen_texture")
    rules.should contain("shader.runtime_baked_branch")
    rules.should contain("shader.duplicate_helper")
  end

  it "promotes warnings to failure under strict mode" do
    src = <<-GD
      shader_type spatial;
      void fragment() {
      \tif (UV.x < 0.0) { discard; }
      }
      GD
    m = Prism::Shader::Analyzer.analyze_source(src, "mobile_warn.gdshader")
    non_strict = Prism::Shader::Checker.check_metrics([m], Prism::Shader::CheckOptions.new(profile: "mobile", strict: false))
    non_strict.passed?.should be_true
    non_strict.warning_count.should eq(1)

    strict_rep = Prism::Shader::Checker.check_metrics([m], Prism::Shader::CheckOptions.new(profile: "mobile", strict: true))
    strict_rep.passed?.should be_false
  end

  it "enforces required regular and global uniform declarations" do
    src = <<-GD
      shader_type spatial;
      global uniform vec3 world_origin_offset;
      uniform float wetness = 0.0;
      void fragment() {
      \tALBEDO = world_origin_offset * wetness;
      }
      GD
    m = Prism::Shader::Analyzer.analyze_source(src, "surface.gdshader")

    ok_opts = Prism::Shader::CheckOptions.new(
      require_uniforms: ["wetness", "world_origin_offset"],
      require_global_uniforms: ["world_origin_offset"]
    )
    ok_rep = Prism::Shader::Checker.check_metrics([m], ok_opts)
    ok_rep.passed?.should be_true

    # Non-global uniform fails require_global_uniforms, missing regular fails require_uniforms
    bad_opts = Prism::Shader::CheckOptions.new(
      require_uniforms: ["missing_flag"],
      require_global_uniforms: ["wetness"]
    )
    bad_rep = Prism::Shader::Checker.check_metrics([m], bad_opts)
    bad_rep.passed?.should be_false
    rules = bad_rep.issues.map(&.rule)
    rules.should contain("shader.missing_uniform")
    rules.should contain("shader.missing_global_uniform")
  end
end
