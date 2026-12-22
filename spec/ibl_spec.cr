require "./spec_helper"

describe Prism::IBL::Baker do
  it "projects uniform white sky to exact unit diffuse SH irradiance" do
    w = 64
    h = 32
    uni = Luster::Image.new(w, h, Luster::ColorSpace::Linear)
    (w * h).times do |idx|
      base = idx * 4
      uni.pixels[base] = 1.0_f32
      uni.pixels[base + 1] = 1.0_f32
      uni.pixels[base + 2] = 1.0_f32
      uni.pixels[base + 3] = 1.0_f32
    end

    sh = Prism::IBL::Baker.project_irradiance_sh(uni)
    sh[0][0].should be_close(1.0, 0.02)
    sh[0][1].should be_close(1.0, 0.02)
    sh[0][2].should be_close(1.0, 0.02)

    irr = Prism::IBL::Baker.render_irradiance_map(sh, 16, 8)
    px = irr.pixel(8, 4)
    px[0].to_f64.should be_close(1.0, 0.03)
    px[1].to_f64.should be_close(1.0, 0.03)
    px[2].to_f64.should be_close(1.0, 0.03)
  end

  it "bakes HDR irradiance, GGX radiance, BRDF LUT, .gdshaderinc, and KTX2 multi-mip radiance" do
    with_temp_dir do |dir|
      yml_path = File.join(dir, "deep_space.ibl.yml")
      File.write(yml_path, <<-YAML)
        name: deep_space_test
        preset: nebula_violet
        source_size: [64, 32]
        irradiance_size: [32, 16]
        radiance_size: [64, 32]
        radiance_samples: 16
        brdf_size: 32
        brdf_samples: 16
        format: hdr
        emit_brdf_lut: true
        emit_gdshaderinc: true
        emit_godot_import: true
        YAML

      recipe = Prism::IBL::Recipe.load_file(yml_path)
      res = Prism.bake_ibl(recipe, output_dir: dir, include_dir: dir, jobs: 2, res_root: dir)

      File.file?(res.irradiance_path).should be_true
      File.file?(res.radiance_path).should be_true
      File.file?(res.brdf_lut_path.not_nil!).should be_true
      File.file?(res.include_path.not_nil!).should be_true

      irr_info = Luster.inspect_file(res.irradiance_path)
      irr_info.width.should eq(32)
      irr_info.height.should eq(16)

      rad_info = Luster.inspect_file(res.radiance_path)
      rad_info.width.should eq(64)
      rad_info.height.should eq(32)

      brdf_info = Luster.inspect_file(res.brdf_lut_path.not_nil!)
      brdf_info.width.should eq(32)
      brdf_info.height.should eq(32)

      irr_imp = File.read("#{res.irradiance_path}.import")
      irr_imp.should contain("compress/mode=0")
      irr_imp.should contain("mipmaps/generate=false")

      rad_imp = File.read("#{res.radiance_path}.import")
      rad_imp.should contain("compress/mode=0")
      rad_imp.should contain("mipmaps/generate=true")

      inc = File.read(res.include_path.not_nil!)
      inc.should contain("PRISM_IBL_SH[9]")
      inc.should contain("prism_ibl_eval_irradiance_sh")
      inc.should contain("prism_ibl_sample_irradiance")
      inc.should contain("prism_ibl_sample_radiance")
      inc.should contain("prism_ibl_sample_brdf")

      ktx_recipe = Prism::IBL::Recipe.new(
        name: "ktx_ibl",
        preset: "deep_space",
        source_width: 32,
        source_height: 16,
        irradiance_width: 16,
        irradiance_height: 8,
        radiance_width: 32,
        radiance_height: 16,
        radiance_samples: 8,
        format: Luster::Format::KTX2,
        emit_brdf_lut: false,
        emit_gdshaderinc: false
      )
      ktx_res = Prism.bake_ibl(ktx_recipe, output_dir: dir, jobs: 2)
      ktx_info = Luster.inspect_file(ktx_res.radiance_path)
      ktx_info.format.should eq(Luster::Format::KTX2)
      ktx_info.mip_levels.should eq(Prism::IBL::Baker::RADIANCE_MIP_LEVELS)
    end
  end

  it "parses ktx2_mode / ktx2_quality and encodes UASTC HDR KTX2 IBL maps via BasisU hook" do
    with_temp_dir do |dir|
      bad_yml = File.join(dir, "bad.ibl.yml")
      File.write(bad_yml, <<-YAML)
        name: bad_mode
        format: ktx2
        ktx2_mode: xuastc_6x6
        YAML
      expect_raises(Prism::ValidationError) do
        Prism::IBL::Recipe.load_file(bad_yml)
      end

      good_yml = File.join(dir, "hdr_ktx.ibl.yml")
      File.write(good_yml, <<-YAML)
        name: hdr_ktx_test
        preset: deep_space
        source_size: [32, 16]
        irradiance_size: [16, 8]
        radiance_size: [32, 16]
        radiance_samples: 8
        format: ktx2
        ktx2_mode: uastc_hdr_6x6i
        ktx2_quality: 77
        emit_brdf_lut: false
        emit_gdshaderinc: false
        YAML

      recipe = Prism::IBL::Recipe.load_file(good_yml)
      recipe.ktx2_mode.should eq(Luster::Ktx2Mode::UastcHdr6x6i)
      recipe.ktx2_quality.should eq(77)

      prev_hdr = Luster::Codec::BasisU.in_process_hdr_encoder
      calls = 0
      begin
        Luster::Codec::BasisU.in_process_hdr_encoder = ->(mips : Array(Array(Luster::Image)), mode : Luster::Ktx2Mode, quality : Int32, _gen_mips : Bool) do
          calls += 1
          mode.should eq(Luster::Ktx2Mode::UastcHdr6x6i)
          quality.should eq(77)
          io = IO::Memory.new
          Luster::Codec::KTX2.encode(mips, io, Luster::GPUPixelFormat::RGBA16F)
          io.to_slice
        end

        res = Prism.bake_ibl(recipe, output_dir: dir, jobs: 2)
        calls.should eq(2)
        File.file?(res.irradiance_path).should be_true
        File.file?(res.radiance_path).should be_true
        res.total_vram_bytes.should be > 0
      ensure
        Luster::Codec::BasisU.in_process_hdr_encoder = prev_hdr
      end
    end
  end

  it "bakes a 6-face RGBA16F KTX2 skybox cubemap preserving dust_transmission alpha and matching SH" do
    with_temp_dir do |dir|
      recipe = Prism::IBL::Recipe.new(
        name: "sector_alpha",
        preset: "nebula_violet",
        source_width: 32,
        source_height: 16,
        irradiance_width: 16,
        irradiance_height: 8,
        radiance_width: 32,
        radiance_height: 16,
        radiance_samples: 8,
        emit_sky_cubemap: true,
        sky_face_size: 32,
        sky_mips: true,
        emit_brdf_lut: false,
        emit_gdshaderinc: false,
        emit_godot_import: true
      )

      res = Prism.bake_ibl(recipe, output_dir: dir, jobs: 2, res_root: dir)
      sky_path = res.sky_cubemap_path.not_nil!
      res.sky_face_size.should eq(32)
      File.file?(sky_path).should be_true
      File.read("#{sky_path}.import").should contain("mipmaps/generate=true")

      info = Luster.inspect_file(sky_path)
      info.format.should eq(Luster::Format::KTX2)
      info.width.should eq(32)
      info.height.should eq(32)
      info.face_count.should eq(6)
      info.mip_levels.should eq(6)

      container = Luster.read_container(sky_path)
      container.mip_levels.size.should eq(6)
      container.mip_levels[0].size.should eq(6)

      min_a = 1.0_f32
      max_a = 0.0_f32
      container.mip_levels[0].each do |face|
        pix = face.pixels
        (0...pix.size).step(4) do |i|
          pix[i].should be >= 0.0_f32
          pix[i + 1].should be >= 0.0_f32
          pix[i + 2].should be >= 0.0_f32
          a = pix[i + 3]
          a.should be >= 0.049_f32
          a.should be <= 1.001_f32
          min_a = a if a < min_a
          max_a = a if a > max_a
        end
      end
      min_a.should be < max_a
      res.sh_coeffs[0].any? { |c| c > 0.0 }.should be_true
    end
  end
end
