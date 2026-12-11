require "./spec_helper"

private def pearson_corr(xs : Array(Float64), ys : Array(Float64)) : Float64
  n = xs.size.to_f64
  mean_x = xs.sum / n
  mean_y = ys.sum / n
  num = 0.0
  den_x = 0.0
  den_y = 0.0
  xs.size.times do |i|
    dx = xs[i] - mean_x
    dy = ys[i] - mean_y
    num += dx * dy
    den_x += dx * dx
    den_y += dy * dy
  end
  den = Math.sqrt(den_x * den_y)
  den > 1e-12 ? num / den : 0.0
end

describe "Phase 2: 3D STBN and Godot 4.5-4.7 shader checks" do
  describe Prism::STBN do
    it "registers stbn preset with uncompressed 64x64x64 defaults" do
      Prism::Bake::Presets.exists?("stbn").should be_true
      Prism::Bake::Presets.default_dimensions("stbn").should eq([64, 64, 64])
      recipe = Prism::Bake::Presets.recipe_for("stbn")
      recipe.vram_compress?.should be_false
      recipe.mipmaps?.should be_false
    end

    it "generates deterministic 3D spatiotemporal blue noise with negative X/Y/Z lag-1 correlation" do
      w = 16
      h = 16
      d = 16
      ch_a = Prism::STBN.generate_channel(w, h, d, 0x57B4_3D00_u64, jobs: 2)
      ch_b = Prism::STBN.generate_channel(w, h, d, 0x57B4_3D00_u64, jobs: 2)
      ch_a.should eq(ch_b)

      slice_n = w * h
      d.times do |z|
        vals = (0...slice_n).map { |i| ch_a[z * slice_n + i].to_f64 }
        mean = vals.sum / slice_n.to_f64
        var = vals.sum { |v| (v - mean) * (v - mean) } / slice_n.to_f64
        mean.should be_close(0.5, 1e-3)
        Math.sqrt(var).should be_close(0.288675, 0.01)
      end

      xs = [] of Float64
      ys_x = [] of Float64
      ys_y = [] of Float64
      ys_z = [] of Float64
      d.times do |z|
        h.times do |y|
          w.times do |x|
            c = ch_a[(z * h + y) * w + x].to_f64
            nx = ch_a[(z * h + y) * w + ((x + 1) % w)].to_f64
            ny = ch_a[(z * h + ((y + 1) % h)) * w + x].to_f64
            nz = ch_a[(((z + 1) % d) * h + y) * w + x].to_f64
            xs << c
            ys_x << nx
            ys_y << ny
            ys_z << nz
          end
        end
      end

      pearson_corr(xs, ys_x).should be < -0.05
      pearson_corr(xs, ys_y).should be < -0.05
      pearson_corr(xs, ys_z).should be < -0.05

      ch2 = Prism::STBN.generate_channel(w, h, d, 0x57B4_3D00_u64 &+ 0x9E37_79B9_7F4A_7C15_u64, jobs: 2)
      c2_vals = ch2.to_a.map(&.to_f64)
      pearson_corr(xs, c2_vals).abs.should be < 0.15
    end

    it "bakes stbn to a tiled PNG and emits uncompressed Godot 4 3d_texture .import sidecar" do
      with_temp_dir do |dir|
        res_dir = File.join(dir, "game")
        out_dir = File.join(res_dir, "textures")
        FileUtils.mkdir_p(out_dir)

        recipe = Prism::Bake::Presets.recipe_for("stbn", dimensions: [16, 16, 16], emit_godot_import: true)
        res = Prism.bake(recipe, output_dir: out_dir, res_root: res_dir)
        res.dimensions.should eq([16, 16, 16])
        res.sheet_dimensions.should eq([64, 64])
        res.slice_layout.should eq([4, 4])

        imp = File.read(res.import_path.not_nil!)
        imp.should contain("type=\"CompressedTexture3D\"")
        imp.should contain("compress/mode=0")
        imp.should contain("mipmaps/generate=false")
      end
    end
  end

  describe "Godot 4.5-4.7 shader checks" do
    it "validates stencil_mode on spatial shaders and rejects invalid shader_type, tokens, and ref values" do
      ok_src = <<-GLSL
        shader_type spatial;
        render_mode unshaded, depth_test_inverted, depth_draw_never;
        stencil_mode read, write, compare_not_equal, 1;
        void fragment() {
          ALBEDO = vec3(0.0, 1.0, 1.0);
        }
        GLSL

      m_ok = Prism::Shader::Analyzer.analyze_source(ok_src, "outline.gdshader")
      m_ok.uses_stencil?.should be_true
      m_ok.uses_depth_test_inverted?.should be_true
      m_ok.stencil_modes.should eq(["read", "write", "compare_not_equal", "1"])

      rep_ok = Prism::Shader::Checker.check_metrics([m_ok])
      rep_ok.passed?.should be_true
      rep_ok.error_count.should eq(0)

      bad_canvas = Prism::Shader::Analyzer.analyze_source(<<-GLSL, "bad_canvas.gdshader")
        shader_type canvas_item;
        stencil_mode read, write_depth_fail, bad_token, 300;
        void fragment() {
          COLOR = vec4(1.0);
        }
        GLSL
      rep_bad = Prism::Shader::Checker.check_metrics([bad_canvas])
      rep_bad.passed?.should be_false
      rules = rep_bad.issues.map(&.rule)
      rules.should contain("shader.stencil_invalid_shader_type")
      rules.should contain("shader.stencil_invalid_token")
      rules.should contain("shader.stencil_reference_range")
    end

    it "emits mobile TBDR depth_texture and stencil advisories" do
      src = <<-GLSL
        shader_type spatial;
        render_mode depth_test_inverted;
        stencil_mode write_depth_fail, compare_always, 2;
        uniform sampler2D depth_tex : hint_depth_texture;
        void fragment() {
          if (texture(depth_tex, SCREEN_UV).r < 0.5) { discard; }
          ALBEDO = vec3(1.0);
        }
        GLSL

      m = Prism::Shader::Analyzer.analyze_source(src, "xray.gdshader")
      rep = Prism::Shader::Checker.check_metrics([m], Prism::Shader::CheckOptions.new(profile: "mobile"))
      rules = rep.issues.map(&.rule)
      rules.should contain("shader.mobile_depth_texture")
      rules.should contain("shader.mobile_stencil_tbdr")
      rules.should contain("shader.mobile_discard")
    end

    it "warns on [0, 1] EMISSION/COLOR clamps under hdr profile and preserves stencil_mode in Cooker" do
      clamped = <<-GLSL
        shader_type spatial;
        stencil_mode read, compare_equal, 4;
        uniform bool use_baked = false;
        void fragment() {
          vec3 glow = vec3(3.0);
          EMISSION = clamp(glow, vec3(0.0), vec3(1.0));
        }
        GLSL

      m_clamped = Prism::Shader::Analyzer.analyze_source(clamped, "clamped.gdshader")
      m_clamped.uses_hdr_output_clamp?.should be_true
      rep_hdr = Prism::Shader::Checker.check_metrics([m_clamped], Prism::Shader::CheckOptions.new(profile: "hdr"))
      rep_hdr.issues.map(&.rule).should contain("shader.hdr_output_clamp")

      hdr_ok = <<-GLSL
        shader_type spatial;
        void fragment() {
          EMISSION = vec3(3.0) * 2.5;
        }
        GLSL
      m_ok = Prism::Shader::Analyzer.analyze_source(hdr_ok, "hdr_ok.gdshader")
      m_ok.uses_hdr_output_clamp?.should be_false
      rep_clean = Prism::Shader::Checker.check_metrics([m_ok], Prism::Shader::CheckOptions.new(profile: "hdr"))
      rep_clean.issues.should be_empty

      cooked_code, _, _ = Prism::Shader::Cooker.cook_source(clamped, options: Prism::Shader::CookOptions.new(defines: {"QUALITY" => "2"}))
      cooked_code.index!("stencil_mode").should be < cooked_code.index!("#define QUALITY 2")
    end
  end
end
