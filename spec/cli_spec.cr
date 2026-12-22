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

      vol_dir = File.join(dir, "volumes")
      vol_out = IO::Memory.new
      Prism::CLI.run(["vol", "--preset", "nebula_volume", "--size", "8x8x8", "-o", vol_dir, "--emit-import", "--res-root", dir, "--json"], stdout: vol_out, stderr: err_io).should eq(0)
      File.file?(File.join(vol_dir, "nebula_volume_occ_pos.png")).should be_true
      File.file?(File.join(vol_dir, "nebula_volume_occ_neg.png")).should be_true
      File.file?(File.join(vol_dir, "nebula_volume_scatter_lut.png")).should be_true
      File.file?(File.join(vol_dir, "nebula_volume_vol.gdshaderinc")).should be_true

      lut_dir = File.join(dir, "luts")
      lut_out = IO::Memory.new
      Prism::CLI.run(["lut", "--preset", "deep_space_cinema", "--size", "8", "-o", lut_dir, "--emit-import", "--res-root", dir, "--json"], stdout: lut_out, stderr: err_io).should eq(0)
      File.file?(File.join(lut_dir, "deep_space_cinema.png")).should be_true
      File.file?(File.join(lut_dir, "deep_space_cinema.png.import")).should be_true

      ibl_dir = File.join(dir, "ibl")
      ibl_out = IO::Memory.new
      Prism::CLI.run(["ibl", "--preset", "deep_space", "-o", ibl_dir, "--emit-brdf-lut", "--emit-import", "--res-root", dir, "--json"], stdout: ibl_out, stderr: err_io).should eq(0)
      File.file?(File.join(ibl_dir, "deep_space_irradiance.hdr")).should be_true
      File.file?(File.join(ibl_dir, "deep_space_radiance.hdr")).should be_true
      File.file?(File.join(ibl_dir, "deep_space_brdf_lut.png")).should be_true
      File.file?(File.join(ibl_dir, "deep_space_ibl.gdshaderinc")).should be_true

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

      # Required uniform and global uniform assertions
      contract_path = File.join(dir, "contract.gdshader")
      File.write(contract_path, <<-GD)
        shader_type spatial;
        global uniform vec3 world_origin_offset;
        uniform float wetness = 0.0;
        void fragment() {
        \tALBEDO = world_origin_offset * wetness;
        }
        GD
      contract_ok = IO::Memory.new
      Prism::CLI.run([
        "check", contract_path,
        "--require-uniform", "wetness",
        "--require-global-uniform", "world_origin_offset",
        "--json",
      ], stdout: contract_ok, stderr: err_io).should eq(0)
      contract_ok.to_s.should contain("\"global_uniform_names\":[\"world_origin_offset\"]")

      contract_fail = IO::Memory.new
      Prism::CLI.run([
        "check", contract_path,
        "--require-global-uniform", "wetness",
        "--json",
      ], stdout: contract_fail, stderr: err_io).should eq(2)
      contract_fail.to_s.should contain("shader.missing_global_uniform")

      # Campaign skybox cubemap emission in prism ibl
      sky_ibl_dir = File.join(dir, "sky_ibl")
      sky_out = IO::Memory.new
      Prism::CLI.run([
        "ibl", "--preset", "deep_space",
        "--emit-sky-cubemap", "--sky-face-size", "16",
        "-o", sky_ibl_dir,
        "--json",
      ], stdout: sky_out, stderr: err_io).should eq(0)
      sky_out.to_s.should contain("\"sky_cubemap_path\":")
      File.file?(File.join(sky_ibl_dir, "deep_space_sky.ktx2")).should be_true

      # Mesh-voxelized 3D crevice occlusion via prism vol --mesh
      tri_glb = File.join(dir, "tri.glb")
      tri_bin = IO::Memory.new
      [0.0_f32, 0.0_f32, 0.0_f32, 1.0_f32, 0.0_f32, 0.0_f32, 0.0_f32, 1.0_f32, 0.0_f32].each do |f|
        IO::ByteFormat::LittleEndian.encode(f, tri_bin)
      end
      tri_slice = tri_bin.to_slice
      tri_json = %({"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],"nodes":[{"mesh":0}],"buffers":[{"byteLength":#{tri_slice.size}}],"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":#{tri_slice.size}}],"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}],"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}]})
      jbytes = tri_json.to_slice
      jpad = (4 - (jbytes.size % 4)) % 4
      total = 12 + 8 + jbytes.size + jpad + 8 + tri_slice.size
      File.open(tri_glb, "wb") do |io|
        IO::ByteFormat::LittleEndian.encode(Prism::Volume::MeshLoader::GLB_MAGIC, io)
        IO::ByteFormat::LittleEndian.encode(2_u32, io)
        IO::ByteFormat::LittleEndian.encode(total.to_u32, io)
        IO::ByteFormat::LittleEndian.encode((jbytes.size + jpad).to_u32, io)
        IO::ByteFormat::LittleEndian.encode(Prism::Volume::MeshLoader::GLB_CHUNK_JSON, io)
        io.write(jbytes)
        jpad.times { io.write_byte(0x20_u8) }
        IO::ByteFormat::LittleEndian.encode(tri_slice.size.to_u32, io)
        IO::ByteFormat::LittleEndian.encode(Prism::Volume::MeshLoader::GLB_CHUNK_BIN, io)
        io.write(tri_slice)
      end
      mesh_vol_dir = File.join(dir, "mesh_vol")
      mesh_vol_out = IO::Memory.new
      Prism::CLI.run([
        "vol", "--mesh", tri_glb,
        "--size", "8x8x8",
        "-o", mesh_vol_dir,
        "--json",
      ], stdout: mesh_vol_out, stderr: err_io).should eq(0)
      mesh_vol_out.to_s.should contain("\"bounds_min\":")
      mesh_vol_out.to_s.should contain("\"bounds_max\":")
      File.file?(File.join(mesh_vol_dir, "tri_vol.gdshaderinc")).should be_true
    end
  end
end
