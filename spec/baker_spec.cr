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
end
