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

  it "voxelizes uncompressed GLB meshes with clamped boundaries, material exclusion, and bounds helpers" do
    with_temp_dir do |dir|
      # Build a hollow open-front box (5 walls of "Hull" material, front face as "HeroGlass" material)
      glb_path = File.join(dir, "cavity.glb")
      write_test_cavity_glb(glb_path)

      recipe_excl = Prism::Volume::Recipe.new(
        name: "cavity_excl",
        source_mesh: glb_path,
        exclude_materials: ["HeroGlass"],
        source_dimensions: [12, 12, 12],
        output_dimensions: [12, 12, 12],
        mode: "six_axis",
        sigma_t: 8.0,
        march_steps: 12,
        march_distance: 0.9,
        ao_rays: 26,
        ao_steps: 10,
        ao_distance: 0.85,
        ray_bias_voxels: 0.0,
        emit_gdshaderinc: true
      )
      recipe_incl = Prism::Volume::Recipe.new(
        name: "cavity_incl",
        source_mesh: glb_path,
        source_dimensions: [12, 12, 12],
        output_dimensions: [12, 12, 12],
        mode: "six_axis",
        sigma_t: 8.0,
        march_steps: 12,
        march_distance: 0.9,
        ao_rays: 26,
        ao_steps: 10,
        ao_distance: 0.85,
        ray_bias_voxels: 0.0,
        emit_gdshaderinc: false
      )

      recipe_excl.wrap_mode.should eq("clamp")
      recipe_excl.emit_scatter_lut?.should be_false

      res_excl = Prism.bake_volume(recipe_excl, output_dir: dir, jobs: 2)
      res_incl = Prism.bake_volume(recipe_incl, output_dir: dir, jobs: 2)

      res_excl.scatter_lut_path.should be_nil
      res_excl.bounds_min.should_not be_nil
      res_excl.bounds_max.should_not be_nil
      inc = File.read(res_excl.include_path.not_nil!)
      inc.should contain("PRISM_VOL_BOUNDS_MIN")
      inc.should contain("PRISM_VOL_BOUNDS_MAX")
      inc.should contain("prism_vol_world_to_uvw")

      # Helper to read +Z transmittance (B channel of occ_pos) & AO (A channel) at voxel (x, y, z)
      read_voxel = ->(path : String, x : Int32, y : Int32, z : Int32) do
        img = Luster.read(path, color_space: Luster::ColorSpace::Linear)
        cols = 4
        tx = z % cols
        ty = z // cols
        px = img.pixel(tx * 12 + x, ty * 12 + y)
        {px[2].to_f64, px[3].to_f64}
      end

      # Exterior air voxel in padding margin vs deep interior crevice voxel near back wall
      _ext_tz, ext_ao = read_voxel.call(res_excl.output_paths[0], 0, 6, 11)
      int_tz_excl, int_ao_excl = read_voxel.call(res_excl.output_paths[0], 6, 6, 2)
      int_tz_incl, int_ao_incl = read_voxel.call(res_incl.output_paths[0], 6, 6, 2)

      # Interior crevice is strictly darker than exterior margin
      int_ao_excl.should be < ext_ao
      # Excluding HeroGlass front pane leaves +Z open compared to including it
      int_tz_excl.should be > int_tz_incl
      int_ao_excl.should be > int_ao_incl

      # Clamped sampler returns 0 outside [0, 1]^3 (no periodic wraparound)
      unit_grid = Slice(Float32).new(4 * 4 * 4, 1.0_f32)
      Prism::Volume::Baker.sample_density_clamped(unit_grid, 4, 4, 4, -0.1, 0.5, 0.5).should eq(0.0)
      Prism::Volume::Baker.sample_density_clamped(unit_grid, 4, 4, 4, 1.1, 0.5, 0.5).should eq(0.0)
    end
  end

  it "rejects GLB meshes declaring EXT_meshopt_compression with a clear ValidationError" do
    with_temp_dir do |dir|
      bad_glb = File.join(dir, "compressed.glb")
      write_minimal_glb_json(bad_glb, %({"asset":{"version":"2.0"},"extensionsRequired":["EXT_meshopt_compression"]}), Bytes.empty)
      expect_raises(Prism::ValidationError, /EXT_meshopt_compression/) do
        Prism::Volume::MeshLoader.load(bad_glb)
      end
    end
  end
end

private def write_minimal_glb_json(path : String, json_text : String, bin : Bytes) : Nil
  json_bytes = json_text.to_slice
  json_pad = (4 - (json_bytes.size % 4)) % 4
  bin_pad = (4 - (bin.size % 4)) % 4
  total_len = 12 + 8 + json_bytes.size + json_pad + (bin.empty? ? 0 : 8 + bin.size + bin_pad)

  File.open(path, "wb") do |io|
    IO::ByteFormat::LittleEndian.encode(Prism::Volume::MeshLoader::GLB_MAGIC, io)
    IO::ByteFormat::LittleEndian.encode(2_u32, io)
    IO::ByteFormat::LittleEndian.encode(total_len.to_u32, io)

    IO::ByteFormat::LittleEndian.encode((json_bytes.size + json_pad).to_u32, io)
    IO::ByteFormat::LittleEndian.encode(Prism::Volume::MeshLoader::GLB_CHUNK_JSON, io)
    io.write(json_bytes)
    json_pad.times { io.write_byte(0x20_u8) }

    unless bin.empty?
      IO::ByteFormat::LittleEndian.encode((bin.size + bin_pad).to_u32, io)
      IO::ByteFormat::LittleEndian.encode(Prism::Volume::MeshLoader::GLB_CHUNK_BIN, io)
      io.write(bin)
      bin_pad.times { io.write_byte(0_u8) }
    end
  end
end

private def write_test_cavity_glb(path : String) : Nil
  # Unit cube [-1, 1]^3: 8 corners
  verts = [
    {-1.0_f32, -1.0_f32, -1.0_f32}, # 0
    {1.0_f32, -1.0_f32, -1.0_f32},  # 1
    {1.0_f32, 1.0_f32, -1.0_f32},   # 2
    {-1.0_f32, 1.0_f32, -1.0_f32},  # 3
    {-1.0_f32, -1.0_f32, 1.0_f32},  # 4
    {1.0_f32, -1.0_f32, 1.0_f32},   # 5
    {1.0_f32, 1.0_f32, 1.0_f32},    # 6
    {-1.0_f32, 1.0_f32, 1.0_f32},   # 7
  ]
  # 5 hull walls (back -Z, left -X, right +X, bottom -Y, top +Y)
  hull_idx = [
    0_u16, 2_u16, 1_u16, 0_u16, 3_u16, 2_u16,
    0_u16, 7_u16, 3_u16, 0_u16, 4_u16, 7_u16,
    1_u16, 2_u16, 6_u16, 1_u16, 6_u16, 5_u16,
    0_u16, 1_u16, 5_u16, 0_u16, 5_u16, 4_u16,
    3_u16, 6_u16, 2_u16, 3_u16, 7_u16, 6_u16,
  ]
  # Front +Z glass cap
  glass_idx = [4_u16, 5_u16, 6_u16, 4_u16, 6_u16, 7_u16]

  bin_io = IO::Memory.new
  verts.each do |vert_x, vert_y, vert_z|
    IO::ByteFormat::LittleEndian.encode(vert_x, bin_io)
    IO::ByteFormat::LittleEndian.encode(vert_y, bin_io)
    IO::ByteFormat::LittleEndian.encode(vert_z, bin_io)
  end
  hull_off = bin_io.pos
  hull_idx.each { |i| IO::ByteFormat::LittleEndian.encode(i, bin_io) }
  glass_off = bin_io.pos
  glass_idx.each { |i| IO::ByteFormat::LittleEndian.encode(i, bin_io) }
  bin_bytes = bin_io.to_slice

  gltf = <<-JSON
    {
      "asset": { "version": "2.0" },
      "scene": 0,
      "scenes": [{ "nodes": [0] }],
      "nodes": [{ "mesh": 0 }],
      "materials": [
        { "name": "Hull" },
        { "name": "HeroGlass" }
      ],
      "buffers": [{ "byteLength": #{bin_bytes.size} }],
      "bufferViews": [
        { "buffer": 0, "byteOffset": 0, "byteLength": #{hull_off} },
        { "buffer": 0, "byteOffset": #{hull_off}, "byteLength": #{glass_off - hull_off} },
        { "buffer": 0, "byteOffset": #{glass_off}, "byteLength": #{bin_bytes.size - glass_off} }
      ],
      "accessors": [
        { "bufferView": 0, "componentType": 5126, "count": 8, "type": "VEC3", "min": [-1,-1,-1], "max": [1,1,1] },
        { "bufferView": 1, "componentType": 5123, "count": #{hull_idx.size}, "type": "SCALAR" },
        { "bufferView": 2, "componentType": 5123, "count": #{glass_idx.size}, "type": "SCALAR" }
      ],
      "meshes": [{
        "primitives": [
          { "attributes": { "POSITION": 0 }, "indices": 1, "material": 0 },
          { "attributes": { "POSITION": 0 }, "indices": 2, "material": 1 }
        ]
      }]
    }
    JSON
  write_minimal_glb_json(path, gltf, bin_bytes)
end
