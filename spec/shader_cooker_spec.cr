require "./spec_helper"

describe Prism::Shader::Cooker do
  it "resolves #include directives, overrides constants, folds branches & ternaries, and strips dead helpers" do
    with_temp_dir do |dir|
      inc_dir = File.join(dir, "include")
      Dir.mkdir_p(inc_dir)
      File.write(File.join(inc_dir, "common.gdshaderinc"), <<-GD)
        float used_helper(float x) {
        \treturn x * 2.0;
        }
        GD

      src = <<-GD
        shader_type spatial;
        #include "common.gdshaderinc"

        uniform bool use_baked_vfx_tex = false;
        uniform sampler2D vfx_noise_tex;

        float dead_leaf(vec2 p) {
        \treturn fract(sin(dot(p, vec2(12.9, 78.2))) * 43758.5);
        }

        float dead_fbm(vec2 p) {
        \treturn dead_leaf(p) * 0.5 + dead_leaf(p * 2.0) * 0.5;
        }

        void fragment() {
        \tconst int STEPS = 18;
        \tfloat val = use_baked_vfx_tex
        \t\t? texture(vfx_noise_tex, UV).r
        \t\t: dead_fbm(UV);
        \tif (use_baked_vfx_tex) {
        \t\tfloat extra = texture(vfx_noise_tex, UV * 2.0).g;
        \t\tval += extra * 0.25;
        \t} else {
        \t\tval += dead_fbm(UV * 3.0);
        \t}
        \tif (!use_baked_vfx_tex) {
        \t\tval *= 0.5;
        \t}
        \tALBEDO = vec3(used_helper(val) / float(STEPS));
        }
        GD

      opts = Prism::Shader::CookOptions.new(
        include_paths: [inc_dir],
        defines: {"STEPS" => "10"},
        specialize_uniforms: {"use_baked_vfx_tex" => true},
        strip_dead_helpers: true
      )

      cooked, folded, stripped = Prism::Shader::Cooker.cook_source(src, File.join(dir, "test.gdshader"), opts)
      folded.should eq(["use_baked_vfx_tex"])
      stripped.should contain("dead_fbm")
      stripped.should contain("dead_leaf")

      cooked.should contain("const int STEPS = 10;")
      cooked.should contain("float used_helper(float x)")
      cooked.should_not contain("#include")
      cooked.should_not contain("use_baked_vfx_tex")
      cooked.should_not contain("dead_fbm")
      cooked.should_not contain("dead_leaf")
      cooked.should contain("texture(vfx_noise_tex, UV).r")
      cooked.should_not contain("val *= 0.5")
    end
  end

  it "preserves lexical blocks when kept branches declare local variables multiple times" do
    src = <<-GD
      shader_type spatial;
      uniform bool use_baked_hyperspace_tex = false;
      uniform sampler2D tex;
      void fragment() {
      \tfloat a = 0.0;
      \tif (use_baked_hyperspace_tex) {
      \t\tfloat u_cyl = UV.x;
      \t\ta += texture(tex, vec2(u_cyl, UV.y)).r;
      \t} else {
      \t\ta += 0.1;
      \t}
      \tif (use_baked_hyperspace_tex) {
      \t\tfloat u_cyl = UV.y;
      \t\ta += texture(tex, vec2(u_cyl, UV.x)).g;
      \t}
      \tALBEDO = vec3(a);
      }
      GD

    opts = Prism::Shader::CookOptions.new(specialize_uniforms: {"use_baked_hyperspace_tex" => true})
    cooked, _folded, _stripped = Prism::Shader::Cooker.cook_source(src, "hyper.gdshader", opts)
    cooked.should_not contain("use_baked_hyperspace_tex")
    # Both scoped blocks keep braces so `u_cyl` does not collide in GLSL
    cooked.scan(/float u_cyl/).size.should eq(2)
    cooked.scan(/^\s*\{\s*$/m).size.should eq(2)
  end

  it "preserves UTF-8 character alignment, handles else-if chains, keeps compound uniforms, and strips overloaded dead helpers" do
    src = <<-GD
      shader_type spatial;
      // Multi-byte UTF-8 comment: nebula — 128³ × curl
      uniform bool use_baked = false;
      uniform bool other_flag = true;

      float dead_ov(vec2 p) { return p.x; }
      float dead_ov(vec3 p) { return p.z; }
      float used_proto(float x);

      void fragment() {
      \tfloat v = 0.0;
      \tif (other_flag) {
      \t\tv += 1.0;
      \t} else if (use_baked) {
      \t\tv += 2.0;
      \t}
      \tif (use_baked && other_flag) {
      \t\tv += 4.0;
      \t}
      \tALBEDO = vec3(used_proto(v));
      }

      float used_proto(float x) {
      \treturn x * 0.5;
      }
      GD

    opts = Prism::Shader::CookOptions.new(
      specialize_uniforms: {"use_baked" => false},
      strip_dead_helpers: true
    )
    cooked, _folded, stripped = Prism::Shader::Cooker.cook_source(src, "utf8.gdshader", opts)
    # UTF-8 comment intact; compound condition preserved uniform bool use_baked declaration
    cooked.should contain("128³ × curl")
    cooked.should contain("uniform bool use_baked = false;")
    # Else-if removed without deleting preceding `}` of `if (other_flag)`
    cooked.should contain("if (other_flag) {\n\t\tv += 1.0;\n\t}")
    cooked.should_not contain("v += 2.0;")
    # Overloaded dead helpers stripped while used helper kept
    cooked.should_not contain("dead_ov")
    cooked.should contain("float used_proto(float x) {")
    stripped.should contain("dead_ov")
  end

  it "preserves line breaks when stripping dead helpers pulled in via #include" do
    with_temp_dir do |dir|
      inc_dir = File.join(dir, "include")
      Dir.mkdir_p(inc_dir)

      File.write(File.join(inc_dir, "atmo.gdshaderinc"), <<-GD)
        // Generated atmo include
        const float PRISM_ATMO_RADIUS = 6360.0;

        // Unused helper
        float atmo_dead(float x) {
        \treturn x * 2.0;
        }
        GD

      File.write(File.join(inc_dir, "vol.gdshaderinc"), <<-GD)
        // Generated vol include
        const vec3 PRISM_VOL_BOUNDS_MAX = vec3(1.0, 2.0, 3.0);

        float vol_dead(vec3 p) {
        \treturn length(p);
        }
        GD

      src = <<-GD
        shader_type spatial;
        #include "atmo.gdshaderinc"
        #include "vol.gdshaderinc"
        global uniform vec3 world_origin_offset;
        uniform float wetness = 0.0;
        void fragment() {
        \tALBEDO = (world_origin_offset * wetness + PRISM_VOL_BOUNDS_MAX) * (PRISM_ATMO_RADIUS * 0.0001);
        }
        GD

      opts = Prism::Shader::CookOptions.new(
        include_paths: [inc_dir],
        strip_dead_helpers: true
      )

      cooked, _folded, stripped = Prism::Shader::Cooker.cook_source(src, File.join(dir, "scene.gdshader"), opts)
      stripped.should contain("atmo_dead")
      stripped.should contain("vol_dead")
      cooked.should_not contain(";//")
      cooked.should_not contain(";global uniform")
      cooked.should contain("\nglobal uniform vec3 world_origin_offset;")

      metrics = Prism::Shader::Analyzer.analyze_source(cooked, "scene.gdshader")
      metrics.global_uniform_names.should contain("world_origin_offset")

      check_opts = Prism::Shader::CheckOptions.new(
        require_uniforms: ["wetness"],
        require_global_uniforms: ["world_origin_offset"]
      )
      report = Prism::Shader::Checker.check_metrics([metrics], check_opts)
      report.passed?.should be_true
      report.issues.should be_empty
    end
  end
end
