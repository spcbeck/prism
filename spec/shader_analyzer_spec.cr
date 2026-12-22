require "./spec_helper"

describe Prism::Shader::Analyzer do
  it "extracts uniforms, sampler3D, nested loop products, and ignores comments" do
    src = <<-GD
      shader_type spatial;
      render_mode unshaded, blend_mix;

      uniform sampler2D depth_tex : hint_depth_texture;
      uniform sampler3D vol_tex;
      uniform bool use_baked_vol_tex = false;
      global uniform vec3 world_origin_offset;
      instance uniform vec3 tint_color = vec3(1.0);
      instance uniform float density = 0.5;
      varying vec3 v_pos;

      // instance uniform vec3 commented_out_uniform = vec3(0.0);
      /* for (int i = 0; i < 999; i++) { discard; } */

      float helper_noise(vec3 p) {
      \treturn fract(sin(dot(p, vec3(12.9898, 78.233, 37.719))) * 43758.5453);
      }

      void fragment() {
      \tconst int VIEW_STEPS = 8;
      \tconst int SUN_STEPS = 4;
      \tfloat acc = 0.0;
      \tfor (int i = 0; i < VIEW_STEPS; i++) {
      \t\tfor (int j = 0; j < SUN_STEPS; j++) {
      \t\t\tacc += helper_noise(v_pos);
      \t\t}
      \t}
      \tif (acc < 0.01) {
      \t\tdiscard;
      \t}
      \tALBEDO = tint_color * acc;
      }
      GD

    m = Prism::Shader::Analyzer.analyze_source(src, "test.gdshader")
    m.shader_type.should eq("spatial")
    m.render_modes.should eq(["unshaded", "blend_mix"])
    m.uniforms.should eq(6)
    m.instance_uniforms.should eq(2)
    m.uniform_names.should contain("world_origin_offset")
    m.uniform_names.should contain("use_baked_vol_tex")
    m.global_uniform_names.should eq(["world_origin_offset"])
    m.samplers.should eq(2)
    m.sampler3d_count.should eq(1)
    m.varyings.should eq(1)
    m.loops.should eq(2)
    m.max_loop_iterations.should eq(8)
    m.max_nested_loop_product.should eq(32)
    m.discards.should eq(1)
    m.uses_depth_texture?.should be_true
    m.uses_screen_texture?.should be_false
    m.use_baked_flags.should eq(["use_baked_vol_tex"])
    m.helper_functions.should eq(["helper_noise"])
    m.helper_fingerprints.has_key?("helper_noise").should be_true
  end
end
