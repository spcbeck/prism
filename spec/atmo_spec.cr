require "./spec_helper"

describe Prism::Atmo::Integrator do
  it "precomputes physical transmittance and multi-scattering LUTs plus .gdshaderinc and lossless .import" do
    with_temp_dir do |dir|
      recipe = Prism::Atmo::Recipe.new(
        name: "earth_test",
        transmittance_size: {32, 16},
        multiscatter_size: {8, 8},
        format: Luster::Format::HDR,
        emit_gdshaderinc: true,
        emit_godot_import: true
      )

      res = Prism.atmo(recipe, output_dir: dir, include_dir: dir, jobs: 2, res_root: dir)
      File.file?(res.transmittance_path).should be_true
      File.file?(res.multiscatter_path).should be_true
      File.file?(res.include_path.not_nil!).should be_true
      res.import_paths.size.should eq(2)

      tr = Luster.read(res.transmittance_path, color_space: Luster::ColorSpace::HDR)
      tr.width.should eq(32)
      tr.height.should eq(16)

      # At top-of-atmosphere looking up (x=0, y=15), transmittance is 1.0;
      # looking horizontally across the ground tangent (x=31, y=0), blue attenuates more than red.
      zenith_top = tr.pixel(0, 15)
      zenith_top[0].should be > 0.98_f32
      zenith_top[2].should be > 0.98_f32

      horizon_ground = tr.pixel(31, 0)
      horizon_ground[0].should be > horizon_ground[2]
      horizon_ground[0].should be < 0.5_f32

      zenith_ground = tr.pixel(0, 0)
      zenith_ground[0].should be > 0.85_f32
      zenith_ground[0].should be > zenith_ground[2]

      ms = Luster.read(res.multiscatter_path, color_space: Luster::ColorSpace::HDR)
      ms.width.should eq(8)
      ms.height.should eq(8)
      ms_zenith = ms.pixel(7, 4)
      ms_zenith[2].should be > 0.0_f32

      inc = File.read(res.include_path.not_nil!)
      inc.should contain("prism_atmo_sample_transmittance")
      inc.should contain("prism_atmo_sample_multiscatter")

      imp = File.read(res.import_paths.first)
      imp.should contain("compress/mode=0")
      imp.should contain("compress/hdr_compression=0")
    end
  end

  it "supports RGBA16F KTX2 atmosphere output and YAML recipe loading" do
    with_temp_dir do |dir|
      yml = File.join(dir, "mars.atmo.yml")
      File.write(yml, <<-YAML)
        preset: mars_dust
        format: ktx2
        transmittance_size: [16, 8]
        multiscatter_size: [8, 8]
        emit_gdshaderinc: false
        YAML

      recipe = Prism::Atmo::Recipe.load_file(yml)
      res = Prism.atmo(recipe, output_dir: dir, jobs: 2)
      res.include_path.should be_nil

      info = Luster.inspect_file(res.transmittance_path)
      info.format.should eq(Luster::Format::KTX2)
      info.gpu_format.should eq("R16G16B16A16_SFLOAT")
    end
  end

  it "intersects the ground on row 0 downward rays in bake_multiscatter with high ground albedo" do
    with_temp_dir do |dir|
      bright_ground = Prism::Atmo::Recipe.new(
        name: "albedo_test",
        transmittance_size: {32, 16},
        multiscatter_size: {16, 16},
        format: Luster::Format::HDR,
        ground_albedo: Prism::Atmo::Vec3.new(0.9, 0.9, 0.9),
        emit_gdshaderinc: false,
        emit_godot_import: false
      )
      res = Prism.atmo(bright_ground, output_dir: dir, jobs: 2)
      ms = Luster.read(res.multiscatter_path, color_space: Luster::ColorSpace::HDR)
      # Row 0 corresponds to r == rp (surface); at x = 15 (mu_s = +1 overhead sun), ground bounce makes red sizable
      row0_overhead = ms.pixel(15, 0)
      row0_overhead[0].should be > 0.15_f32
    end
  end
end
