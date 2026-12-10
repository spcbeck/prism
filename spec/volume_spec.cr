require "./spec_helper"

describe Prism::Volume::Baker do
  it "bakes six_axis 3D occlusion, directional shadows, scatter LUT, and .gdshaderinc from nebula_volume" do
    with_temp_dir do |dir|
      vol_res = Prism.bake_preset(
        "nebula_volume",
        output_dir: dir,
        dimensions: [16, 16, 16],
        emit_godot_import: false,
        jobs: 2
      )

      recipe_path = File.join(dir, "nebula_lighting.vol.yml")
      File.write(recipe_path, <<-YAML)
        name: nebula_lighting
        source_volume: #{vol_res.output_path}
        source_dimensions: [16, 16, 16]
        source_slice_layout: [4, 4]
        output_dimensions: [8, 8, 8]
        mode: six_axis
        sigma_t: 3.4
        march_steps: 12
        ao_rays: 14
        ao_steps: 6
        emit_scatter_lut: true
        emit_gdshaderinc: true
        emit_godot_import: true
        YAML

      out_dir = File.join(dir, "out")
      inc_dir = File.join(dir, "inc")
      recipe = Prism::Volume::Recipe.load_file(recipe_path)
      res = Prism.bake_volume(recipe, output_dir: out_dir, include_dir: inc_dir, jobs: 2, res_root: dir)

      res.mode.should eq("six_axis")
      res.output_paths.size.should eq(2)
      res.output_paths.each { |p| File.file?(p).should be_true }

      pos_info = Luster.inspect_file(res.output_paths[0])
      # 8x8x8 -> auto layout [4, 2] => 32x16 sheet
      pos_info.width.should eq(32)
      pos_info.height.should eq(16)

      pos_imp = File.read("#{res.output_paths[0]}.import")
      pos_imp.should contain("importer=\"3d_texture\"")
      pos_imp.should contain("slices/horizontal=4")
      pos_imp.should contain("slices/vertical=2")

      lut_path = res.scatter_lut_path.not_nil!
      File.file?(lut_path).should be_true
      lut_info = Luster.inspect_file(lut_path)
      lut_info.width.should eq(128)
      lut_info.height.should eq(32)
      lut_imp = File.read("#{lut_path}.import")
      lut_imp.should contain("compress/mode=0")
      lut_imp.should contain("mipmaps/generate=false")

      inc_path = res.include_path.not_nil!
      inc = File.read(inc_path)
      inc.should contain("prism_vol_sample_six_axis")
      inc.should contain("prism_vol_sample_scatter_lut")
      inc.should contain("PRISM_VOL_PHASE_SCALE")
    end
  end

  it "produces lower transmittance in dense volumes than in empty volumes (Beer-Lambert monotonicity)" do
    with_temp_dir do |dir|
      empty_path = File.join(dir, "empty.png")
      dense_path = File.join(dir, "dense.png")

      empty_img = Luster::Image.new(16, 16, Luster::ColorSpace::Linear)
      empty_img.pixels.fill(0.0_f32)
      Luster.write(empty_path, empty_img, format: Luster::Format::PNG, bit_depth: 8, lossless: true)

      dense_img = Luster::Image.new(16, 16, Luster::ColorSpace::Linear)
      dense_img.pixels.fill(1.0_f32)
      Luster.write(dense_path, dense_img, format: Luster::Format::PNG, bit_depth: 8, lossless: true)

      r_empty = Prism::Volume::Recipe.new(
        name: "empty",
        source_volume: empty_path,
        source_dimensions: [8, 8, 4],
        source_slice_layout: {2, 2},
        output_dimensions: [4, 4, 4],
        mode: "six_axis",
        sigma_t: 4.0,
        march_steps: 8,
        ao_rays: 8,
        ao_steps: 4,
        emit_scatter_lut: false,
        emit_gdshaderinc: false
      )
      r_dense = Prism::Volume::Recipe.new(
        name: "dense",
        source_volume: dense_path,
        source_dimensions: [8, 8, 4],
        source_slice_layout: {2, 2},
        output_dimensions: [4, 4, 4],
        mode: "six_axis",
        sigma_t: 4.0,
        march_steps: 8,
        ao_rays: 8,
        ao_steps: 4,
        emit_scatter_lut: false,
        emit_gdshaderinc: false
      )

      res_empty = Prism.bake_volume(r_empty, output_dir: dir, jobs: 2)
      res_dense = Prism.bake_volume(r_dense, output_dir: dir, jobs: 2)

      px_empty = Luster.read(res_empty.output_paths[0], color_space: Luster::ColorSpace::Linear).pixels
      px_dense = Luster.read(res_dense.output_paths[0], color_space: Luster::ColorSpace::Linear).pixels

      px_empty[0].should be_close(1.0_f32, 0.02_f32)
      px_empty[3].should be_close(1.0_f32, 0.02_f32)
      px_dense[0].should be < 0.25_f32
      px_dense[3].should be < px_empty[3]
    end
  end

  it "supports bent_ao mode and inline 3D preset baking" do
    with_temp_dir do |dir|
      recipe = Prism::Volume::Recipe.new(
        name: "nebula_bent",
        preset: "nebula_volume",
        source_dimensions: [16, 16, 16],
        output_dimensions: [8, 8, 8],
        mode: "bent_ao",
        march_steps: 8,
        ao_rays: 12,
        ao_steps: 6,
        emit_scatter_lut: false,
        emit_gdshaderinc: true,
        emit_godot_import: true
      )

      res = Prism.bake_volume(recipe, output_dir: dir, jobs: 2, res_root: dir)
      res.mode.should eq("bent_ao")
      res.output_paths.size.should eq(1)
      res.scatter_lut_path.should be_nil
      File.read(res.include_path.not_nil!).should contain("prism_vol_sample_bent_ao")
      File.read(res.import_paths[0]).should contain("importer=\"3d_texture\"")
    end
  end

  it "wraps POT and non-POT NoiseMath.wrap_int identically and matches march_transmittance to exp(-sigma_t * march_optical_depth)" do
    [-17, -16, -1, 0, 1, 15, 16, 17, 255].each do |v|
      Prism::NoiseMath.wrap_int(v, 16).should eq(((v % 16) + 16) % 16)
      Prism::NoiseMath.wrap_int(v, 12).should eq(((v % 12) + 12) % 12)
      Prism::NoiseMath.wrap_int(v, 7).should eq(((v % 7) + 7) % 7)
    end

    grid = Slice(Float32).new(8 * 8 * 8, 0.5_f32)
    tau = Prism::Volume::Baker.march_optical_depth(grid, 8, 8, 8, 0.25, 0.5, 0.75, 1.0, 0.0, 0.0, 8, 0.5)
    t_dir = Prism::Volume::Baker.march_transmittance(grid, 8, 8, 8, 0.25, 0.5, 0.75, 1.0, 0.0, 0.0, 8, 0.5, 3.4)
    t_dir.should be_close(::Math.exp(-3.4 * tau), 1e-12)
  end
end
