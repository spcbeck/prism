require "./spec_helper"

describe Prism::Lut::Baker do
  it "parses Adobe .cube files, resamples trilinearly, and preserves identity LUT round-trip" do
    cube_text = <<-CUBE
      TITLE "Identity 2x2x2"
      LUT_3D_SIZE 2
      DOMAIN_MIN 0.0 0.0 0.0
      DOMAIN_MAX 1.0 1.0 1.0
      0.0 0.0 0.0
      1.0 0.0 0.0
      0.0 1.0 0.0
      1.0 1.0 0.0
      0.0 0.0 1.0
      1.0 0.0 1.0
      0.0 1.0 1.0
      1.0 1.0 1.0
      CUBE

    cube = Prism::Lut::CubeParser.parse(cube_text)
    cube.title.should eq("Identity 2x2x2")
    cube.size.should eq(2)
    sample = cube.sample_trilinear(0.25, 0.5, 0.75)
    sample[0].should be_close(0.25, 1e-6)
    sample[1].should be_close(0.5, 1e-6)
    sample[2].should be_close(0.75, 1e-6)

    with_temp_dir do |dir|
      cube_path = File.join(dir, "identity.cube")
      File.write(cube_path, cube_text)
      recipe = Prism::Lut::Recipe.new(
        name: "identity_test",
        source_cube: cube_path,
        size: 16,
        layout: "3d_strip",
        emit_godot_import: true
      )
      res = Prism.bake_lut(recipe, output_dir: dir, res_root: dir, jobs: 2)
      res.sheet_dimensions.should eq([256, 16])
      res.slice_layout.should eq([16, 1])

      img = Luster.read(res.output_path, color_space: Luster::ColorSpace::Linear)
      inv = 1.0 / 15.0
      [0, 5, 10, 15].each do |slice_z|
        [0, 7, 15].each do |row_y|
          [0, 8, 15].each do |col_x|
            px = img.pixel(slice_z * 16 + col_x, row_y)
            px[0].to_f64.should be_close(col_x.to_f64 * inv, 1.0 / 255.0 + 1e-4)
            px[1].to_f64.should be_close(row_y.to_f64 * inv, 1.0 / 255.0 + 1e-4)
            px[2].to_f64.should be_close(slice_z.to_f64 * inv, 1.0 / 255.0 + 1e-4)
          end
        end
      end

      imp = File.read(res.import_path.not_nil!)
      imp.should contain("importer=\"3d_texture\"")
      imp.should contain("type=\"CompressedTexture3D\"")
      imp.should contain("compress/mode=0")
      imp.should contain("mipmaps/generate=false")
      imp.should contain("slices/horizontal=16")
      imp.should contain("slices/vertical=1")
    end
  end

  it "bakes built-in color-grading presets with expected warm/cool directional shifts" do
    with_temp_dir do |dir|
      yml_path = File.join(dir, "grades.lut.yml")
      File.write(yml_path, <<-YAML)
        size: 16
        layout: 3d_strip
        emit_godot_import: true
        luts:
          - name: amber_test
            preset: amber_frontier
          - name: glacial_test
            preset: glacial_void
        YAML

      recipes = Prism::Lut::Recipe.load_file(yml_path)
      recipes.size.should eq(2)
      warm_res = Prism.bake_lut(recipes[0], output_dir: dir, res_root: dir, jobs: 2)
      cool_res = Prism.bake_lut(recipes[1], output_dir: dir, res_root: dir, jobs: 2)

      warm_img = Luster.read(warm_res.output_path, color_space: Luster::ColorSpace::Linear)
      cool_img = Luster.read(cool_res.output_path, color_space: Luster::ColorSpace::Linear)

      # Sample neutral gray voxel (8, 8, 8)
      warm_gray = warm_img.pixel(8 * 16 + 8, 8)
      cool_gray = cool_img.pixel(8 * 16 + 8, 8)

      warm_gray[0].should be > warm_gray[2]
      cool_gray[2].should be > cool_gray[0]
    end
  end
end
