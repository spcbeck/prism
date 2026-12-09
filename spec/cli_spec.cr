require "./spec_helper"

describe Prism::CLI do
  it "prints version and scaffolds starter recipes via init" do
    out_io = IO::Memory.new
    err_io = IO::Memory.new
    Prism::CLI.run(["--version"], stdout: out_io, stderr: err_io).should eq(0)
    out_io.to_s.strip.should eq("prism #{Prism::VERSION}")

    with_temp_dir do |dir|
      init_out = IO::Memory.new
      Prism::CLI.run(["init", dir, "--json"], stdout: init_out, stderr: err_io).should eq(0)
      File.file?(File.join(dir, "bakes.prism.yml")).should be_true
      File.file?(File.join(dir, "earthlike.atmo.yml")).should be_true
    end
  end

  it "runs bake, atmo, shader cook, inspect, and check with proper exit codes" do
    with_temp_dir do |dir|
      out_io = IO::Memory.new
      err_io = IO::Memory.new

      bake_dir = File.join(dir, "baked")
      Prism::CLI.run(["bake", "--preset", "vfx_noise", "--size", "16x16", "-o", bake_dir, "--json"], stdout: out_io, stderr: err_io).should eq(0)
      File.file?(File.join(bake_dir, "vfx_noise.png")).should be_true

      shader_src_dir = File.join(dir, "shaders_src")
      Dir.mkdir_p(shader_src_dir)
      shader_path = File.join(shader_src_dir, "fx.gdshader")
      File.write(shader_path, <<-GD)
        shader_type spatial;
        uniform bool use_baked_vfx_tex = false;
        uniform sampler2D vfx_noise_tex;
        float fallback_noise(vec2 p) { return fract(p.x * 13.0); }
        void fragment() {
        \tfloat n = use_baked_vfx_tex ? texture(vfx_noise_tex, UV).r : fallback_noise(UV);
        \tALBEDO = vec3(n);
        }
        GD

      # Uncooked shader fails `--forbid-baked-branch` with exit code 2
      check_out = IO::Memory.new
      Prism::CLI.run(["check", shader_src_dir, "--forbid-baked-branch", "--json"], stdout: check_out, stderr: err_io).should eq(2)

      # Cook shader with specialization -> passes `--forbid-baked-branch` with exit code 0
      cooked_dir = File.join(dir, "shaders_cooked")
      cook_out = IO::Memory.new
      Prism::CLI.run(["shader", "cook", shader_src_dir, "-o", cooked_dir, "--specialize", "use_baked_vfx_tex=true", "--json"], stdout: cook_out, stderr: err_io).should eq(0)

      recheck_out = IO::Memory.new
      Prism::CLI.run(["check", cooked_dir, "--forbid-baked-branch", "--json"], stdout: recheck_out, stderr: err_io).should eq(0)

      inspect_out = IO::Memory.new
      Prism::CLI.run(["inspect", cooked_dir, "--json"], stdout: inspect_out, stderr: err_io).should eq(0)
      inspect_out.to_s.should contain("\"total_shaders\":1")
    end
  end
end
