require "./spec_helper"

describe Prism::Bake::Baker do
  it "bakes all 2D presets at small test sizes with valid linear PNG output" do
    with_temp_dir do |dir|
      %w[vfx_noise hyperspace molten_crust micro_detail cloud_shape cloud_lighting planet_detail].each do |preset|
        res = Prism.bake_preset(preset, output_dir: dir, dimensions: [32, 32], emit_godot_import: true, jobs: 2)
        File.file?(res.output_path).should be_true
        res.import_path.should_not be_nil
        File.file?(res.import_path.not_nil!).should be_true

        info = Luster.inspect_file(res.output_path)
        info.width.should eq(32)
        info.height.should eq(32)

        imp = File.read(res.import_path.not_nil!)
        imp.should contain("importer=\"texture\"")
        imp.should contain("compress/mode=2")
      end
    end
  end

  it "bakes 3D nebula_volume into a tiled slice-sheet PNG with Godot 4 3d_texture .import" do
    with_temp_dir do |dir|
      res = Prism.bake_preset(
        "nebula_volume",
        output_dir: dir,
        dimensions: [16, 16, 16],
        emit_godot_import: true,
        res_root: dir,
        jobs: 2
      )
      res.dimensions.should eq([16, 16, 16])
      res.slice_layout.should eq([4, 4])
      res.sheet_dimensions.should eq([64, 64])

      info = Luster.inspect_file(res.output_path)
      info.width.should eq(64)
      info.height.should eq(64)

      imp = File.read(res.import_path.not_nil!)
      imp.should contain("importer=\"3d_texture\"")
      imp.should contain("type=\"CompressedTexture3D\"")
      imp.should contain("slices/horizontal=4")
      imp.should contain("slices/vertical=4")
      imp.should contain("source_file=\"res://nebula_volume.png\"")
    end
  end

  it "parses and executes custom YAML recipes including multi-texture files and KTX2 output" do
    with_temp_dir do |dir|
      recipe_path = File.join(dir, "custom.prism.yml")
      File.write(recipe_path, <<-YAML)
        emit_godot_import: false
        textures:
          - name: custom_noise
            dimensions: [16, 16]
            format: png
            channels:
              r: { generator: perlin2, period: 4, octaves: 3 }
              g: { generator: worley2_edge, period: 4, invert: true }
              b: { generator: ridged2, period: 6, period_y: 3 }
              a: { generator: constant, value: 0.5 }
          - name: tiny_ktx
            preset: vfx_noise
            dimensions: [16, 16]
            format: ktx2
        YAML

      recipes = Prism::Bake::Recipe.load_file(recipe_path)
      recipes.size.should eq(2)

      out_dir = File.join(dir, "out")
      r1 = Prism.bake(recipes[0], output_dir: out_dir)
      r2 = Prism.bake(recipes[1], output_dir: out_dir)

      File.file?(r1.output_path).should be_true
      img1 = Luster.read(r1.output_path, color_space: Luster::ColorSpace::Linear)
      img1.pixel(0, 0)[3].should be_close(0.5_f32, 0.02_f32)

      k_info = Luster.inspect_file(r2.output_path)
      k_info.format.should eq(Luster::Format::KTX2)
      k_info.width.should eq(16)
    end
  end

  it "evaluates analytic periodic_perlin3_grad and divergence-free periodic curl3 fields" do
    h = 1e-5
    [{0.13, 0.41, 0.77}, {0.62, 0.18, 0.34}, {0.89, 0.73, 0.05}].each do |coord|
      u, v, w = coord
      val, du, dv, dw = Prism::NoiseMath.periodic_perlin3_grad(u, v, w, 4)
      (val * 0.5 + 0.5).clamp(0.0, 1.0).should be_close(Prism::NoiseMath.periodic_perlin3(u, v, w, 4), 1e-9)

      num_du = (Prism::NoiseMath.periodic_perlin3_grad(u + h, v, w, 4)[0] - Prism::NoiseMath.periodic_perlin3_grad(u - h, v, w, 4)[0]) / (2.0 * h)
      num_dv = (Prism::NoiseMath.periodic_perlin3_grad(u, v + h, w, 4)[0] - Prism::NoiseMath.periodic_perlin3_grad(u, v - h, w, 4)[0]) / (2.0 * h)
      num_dw = (Prism::NoiseMath.periodic_perlin3_grad(u, v, w + h, 4)[0] - Prism::NoiseMath.periodic_perlin3_grad(u, v, w - h, 4)[0]) / (2.0 * h)

      du.should be_close(num_du, 1e-4)
      dv.should be_close(num_dv, 1e-4)
      dw.should be_close(num_dw, 1e-4)

      c0 = Prism::NoiseMath.periodic_curl3(u, v, w, 4)
      c1 = Prism::NoiseMath.periodic_curl3(u + 1.0, v + 1.0, w + 1.0, 4)
      c0[0].should be_close(c1[0], 1e-9)
      c0[1].should be_close(c1[1], 1e-9)
      c0[2].should be_close(c1[2], 1e-9)

      hd = 1e-4
      dcx_du = (Prism::NoiseMath.periodic_curl3(u + hd, v, w, 4)[0] - Prism::NoiseMath.periodic_curl3(u - hd, v, w, 4)[0]) / (2.0 * hd)
      dcy_dv = (Prism::NoiseMath.periodic_curl3(u, v + hd, w, 4)[1] - Prism::NoiseMath.periodic_curl3(u, v - hd, w, 4)[1]) / (2.0 * hd)
      dcz_dw = (Prism::NoiseMath.periodic_curl3(u, v, w + hd, 4)[2] - Prism::NoiseMath.periodic_curl3(u, v, w - hd, 4)[2]) / (2.0 * hd)
      (dcx_du + dcy_dv + dcz_dw).abs.should be < 1e-3

      f0 = Prism::NoiseMath.periodic_fbm_curl3(u, v, w, 4, 2)
      f1 = Prism::NoiseMath.periodic_fbm_curl3(u + 1.0, v + 1.0, w + 1.0, 4, 2)
      4.times { |idx| f0[idx].should be_close(f1[idx], 1e-9) }
    end
  end

  it "bakes 3D nebula_curl preset and custom fbm_curl3 YAML recipes into 3d_texture slice sheets" do
    Prism::Bake::Presets.default_dimensions("nebula_curl").should eq([128, 128, 128])

    with_temp_dir do |dir|
      res = Prism.bake_preset(
        "nebula_curl",
        output_dir: dir,
        dimensions: [16, 16, 16],
        emit_godot_import: true,
        res_root: dir,
        jobs: 2
      )
      res.dimensions.should eq([16, 16, 16])
      res.slice_layout.should eq([4, 4])
      res.sheet_dimensions.should eq([64, 64])

      imp = File.read(res.import_path.not_nil!)
      imp.should contain("importer=\"3d_texture\"")
      imp.should contain("slices/horizontal=4")
      imp.should contain("slices/vertical=4")

      img = Luster.read(res.output_path, color_space: Luster::ColorSpace::Linear)
      p0 = img.pixel(0, 0)
      p1 = img.pixel(9, 7)
      diff = (p0[0] - p1[0]).abs + (p0[1] - p1[1]).abs + (p0[2] - p1[2]).abs + (p0[3] - p1[3]).abs
      diff.should be > 0.05_f32

      recipe_path = File.join(dir, "curl_custom.prism.yml")
      File.write(recipe_path, <<-YAML)
        name: curl_custom
        dimensions: [8, 8, 8]
        format: png
        mipmaps: false
        emit_godot_import: false
        channels:
          r: { generator: fbm_curl3_x, period: 4, octaves: 2 }
          g: { generator: fbm_curl3_y, period: 4, octaves: 2 }
          b: { generator: fbm_curl3_z, period: 4, octaves: 2 }
          a: { generator: fbm_curl3_mag, period: 4, octaves: 2 }
        YAML

      recipes = Prism::Bake::Recipe.load_file(recipe_path)
      custom_res = Prism.bake(recipes[0], output_dir: dir, jobs: 2)
      File.file?(custom_res.output_path).should be_true
      custom_res.sheet_dimensions.should eq([32, 16])
    end
  end

  it "emits compress/normal_map=0 for packed RGBA presets and compress/normal_map=1 only when normal_map is enabled" do
    with_temp_dir do |dir|
      molten = Prism.bake_preset("molten_crust", output_dir: dir, dimensions: [16, 16], emit_godot_import: true)
      File.read(molten.import_path.not_nil!).should contain("compress/normal_map=0")

      yaml_path = File.join(dir, "explicit_normal.prism.yml")
      File.write(yaml_path, <<-YAML)
        name: explicit_normal
        preset: vfx_noise
        dimensions: [16, 16]
        emit_godot_import: true
        normal_map: true
        YAML
      rec = Prism::Bake::Recipe.load_file(yaml_path).first
      nrm = Prism.bake(rec, output_dir: dir)
      File.read(nrm.import_path.not_nil!).should contain("compress/normal_map=1")
    end
  end
end
