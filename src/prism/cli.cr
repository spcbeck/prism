require "json"
require "option_parser"
require "../prism"

module Prism
  module CLI
    def self.run(argv : Array(String), stdout : IO = STDOUT, stderr : IO = STDERR) : Int32
      if argv.empty?
        print_root_help(stdout)
        return 0
      end

      cmd = argv.first
      rest = argv[1..]

      case cmd
      when "-v", "--version", "version"
        stdout.puts "prism #{Prism::VERSION}"
        0
      when "-h", "--help", "help"
        print_root_help(stdout)
        0
      when "init"
        run_init(rest, stdout)
      when "bake"
        run_bake(rest, stdout)
      when "atmo"
        run_atmo(rest, stdout)
      when "vol"
        run_volume(rest, stdout)
      when "lut"
        run_lut(rest, stdout)
      when "ibl"
        run_ibl(rest, stdout)
      when "shader"
        run_shader(rest, stdout)
      when "check"
        run_check(rest, stdout)
      when "inspect"
        run_inspect(rest, stdout)
      else
        stderr.puts "Unknown command '#{cmd}'. Run `prism --help` for usage."
        1
      end
    rescue ex : Prism::Error | Luster::Error | OptionParser::Exception | ArgumentError
      stderr.puts "Error: #{ex.message}"
      1
    end

    private def self.print_root_help(io : IO) : Nil
      io.puts <<-HELP
        prism #{Prism::VERSION} — Shader optimizer, GPU budget auditor, procedural baker & atmosphere LUT generator

        Usage:
          prism <command> [options]

        Commands:
          init [DIR]                  Scaffold starter *.prism.yml and *.atmo.yml recipes
          bake [PATH] [options]       Bake 2D/3D procedural textures from recipes or presets
          atmo [PATH] [options]       Precompute physical atmosphere transmittance & multi-scattering LUTs
          vol [PATH] [options]        Bake 3D directional shadow, AO & dual-lobe scattering volumes (*.vol.yml)
          lut [PATH] [options]        Convert .cube or *.lut.yml grades into Godot 4 3D/2D color-grading strips
          ibl [PATH] [options]        Bake L2 SH irradiance, GGX radiance & split-sum BRDF sky IBL maps (*.ibl.yml)
          shader cook IN -o OUT       Bundle includes, fold specialized uniforms, strip dead helpers
          check PATH... [options]     Audit shaders against Godot 4 / mobile GPU budgets (exit 2 on fail)
          inspect PATH... [options]   Report static shader complexity metrics

        Global flags:
          -v, --version               Print version
          -h, --help                  Show this help
        HELP
    end

    private def self.run_init(args : Array(String), stdout : IO) : Int32
      json_out = false
      force = false

      positional, help_shown = parse_options(args, stdout) do |p|
        p.banner = "Usage: prism init [DIR] [--force] [--json]"
        p.on("-f", "--force", "Overwrite existing starter recipe files") { force = true }
        p.on("--json", "Emit JSON summary") { json_out = true }
      end
      return 0 if help_shown
      dir = positional.first? || "."

      abs_dir = File.expand_path(dir)
      bakes_path = File.join(abs_dir, "bakes.prism.yml")
      atmo_path = File.join(abs_dir, "earthlike.atmo.yml")

      created = [] of String
      if force || !File.exists?(bakes_path)
        Luster.atomic_write(bakes_path, &.print(starter_bakes_yaml))
        created << bakes_path
      end
      if force || !File.exists?(atmo_path)
        Luster.atomic_write(atmo_path, &.print(starter_atmo_yaml))
        created << atmo_path
      end

      if json_out
        stdout.puts({directory: abs_dir, created: created}.to_json)
      else
        if created.empty?
          stdout.puts "Starter recipes already exist in #{abs_dir} (pass --force to overwrite)."
        else
          created.each { |c| stdout.puts "Created #{c}" }
        end
      end
      0
    end

    private def self.run_bake(args : Array(String), stdout : IO) : Int32
      out_dir = "./out"
      preset_opt : String? = nil
      size_opt : String? = nil
      format_opt : String? = nil
      bit_depth_opt : Int32? = nil
      emit_import = false
      res_root : String? = nil
      jobs = Parallel.default_jobs
      json_out = false

      positional, help_shown = parse_options(args, stdout) do |p|
        p.banner = "Usage: prism bake [RECIPE_OR_PRESET] [-o OUT_DIR] [options]"
        p.on("-o DIR", "--out DIR", "Output directory (default ./out)") { |v| out_dir = v }
        p.on("--preset NAME", "Bake built-in preset (#{Bake::Presets::NAMES.join(", ")})") { |v| preset_opt = v }
        p.on("--size WxH", "Override dimensions (WxH or WxHxD)") { |v| size_opt = v }
        p.on("--format FMT", "Output format: png, png16, ktx2") { |v| format_opt = v }
        p.on("--bit-depth BITS", "PNG bit depth: 8 or 16") { |v| bit_depth_opt = v.to_i32 }
        p.on("--emit-import", "Write Godot 4 .import sidecar files") { emit_import = true }
        p.on("--res-root DIR", "Godot project root for res:// paths in .import") { |v| res_root = v }
        p.on("-j N", "--jobs N", "Worker count") { |v| jobs = Math.max(1, v.to_i32) }
        p.on("--json", "Emit JSON output") { json_out = true }
      end
      return 0 if help_shown

      fmt, depth = resolve_bake_format(format_opt, bit_depth_opt)
      dims = size_opt.try { |s| Bake::Recipe.parse_dimensions(s) }

      recipes = [] of Bake::Recipe
      if pname = preset_opt
        recipes << Bake::Presets.recipe_for(
          pname,
          dimensions: dims,
          format: fmt || Luster::Format::PNG,
          bit_depth: depth || 8,
          emit_godot_import: emit_import
        )
      elsif positional.empty?
        raise ValidationError.new("Specify a *.prism.yml recipe path/directory or --preset NAME")
      else
        positional.each do |target|
          if File.file?(target)
            loaded = Bake::Recipe.load_file(target)
            loaded.each { |r| recipes << override_bake_recipe(r, dims, fmt, depth, emit_import) }
          elsif Dir.exists?(target)
            files = Dir.glob(File.join(target, "**", "*.prism.{yml,yaml}")).sort!
            raise ValidationError.new("No *.prism.yml files found under '#{target}'") if files.empty?
            files.each do |f|
              Bake::Recipe.load_file(f).each { |r| recipes << override_bake_recipe(r, dims, fmt, depth, emit_import) }
            end
          elsif Bake::Presets.exists?(target)
            recipes << Bake::Presets.recipe_for(
              target,
              dimensions: dims,
              format: fmt || Luster::Format::PNG,
              bit_depth: depth || 8,
              emit_godot_import: emit_import
            )
          else
            raise ValidationError.new("Bake recipe or preset not found: '#{target}'")
          end
        end
      end

      results = recipes.map do |r|
        Bake::Baker.bake(r, output_dir: out_dir, jobs: jobs, res_root: res_root)
      end

      if json_out
        stdout.puts(results.to_json)
      else
        results.each do |res|
          dim_str = res.dimensions.join("x")
          stdout.puts "Baked #{res.name} (#{dim_str}, #{res.format}) -> #{res.output_path} (#{format_bytes(res.disk_bytes)}, BC7=#{format_bytes(res.bc7_vram_bytes)}, #{res.elapsed_ms}ms)"
        end
      end
      0
    end

    private def self.run_atmo(args : Array(String), stdout : IO) : Int32
      out_dir = "./out"
      include_dir : String? = nil
      no_include = false
      preset_opt : String? = nil
      format_opt : String? = nil
      emit_import = false
      res_root : String? = nil
      jobs = Parallel.default_jobs
      json_out = false

      positional, help_shown = parse_options(args, stdout) do |p|
        p.banner = "Usage: prism atmo [RECIPE_OR_PRESET] [-o OUT_DIR] [options]"
        p.on("-o DIR", "--out DIR", "Output LUT directory (default ./out)") { |v| out_dir = v }
        p.on("--preset NAME", "Built-in atmosphere preset (#{Atmo::Recipe::PRESET_NAMES.join(", ")})") { |v| preset_opt = v }
        p.on("--format FMT", "LUT format: hdr or ktx2") { |v| format_opt = v }
        p.on("--emit-include DIR", "Write matching .gdshaderinc helper into DIR") { |v| include_dir = v }
        p.on("--no-include", "Skip writing .gdshaderinc helper") { no_include = true }
        p.on("--emit-import", "Write Godot 4 lossless HDR .import sidecars") { emit_import = true }
        p.on("--res-root DIR", "Godot project root for res:// paths in .import") { |v| res_root = v }
        p.on("-j N", "--jobs N", "Worker count") { |v| jobs = Math.max(1, v.to_i32) }
        p.on("--json", "Emit JSON output") { json_out = true }
      end
      return 0 if help_shown

      fmt_override = format_opt.try { |s| Luster::Format.parse(s) }
      recipes = [] of Atmo::Recipe

      if pname = preset_opt
        recipes << Atmo::Recipe.preset(
          pname,
          format: fmt_override || Luster::Format::HDR,
          emit_gdshaderinc: !no_include,
          emit_godot_import: emit_import
        )
      elsif positional.empty?
        raise ValidationError.new("Specify an *.atmo.yml recipe path or --preset NAME")
      else
        positional.each do |target|
          if File.file?(target)
            r = Atmo::Recipe.load_file(target)
            recipes << override_atmo_recipe(r, fmt_override, no_include ? false : nil, emit_import ? true : nil)
          elsif Dir.exists?(target)
            files = Dir.glob(File.join(target, "**", "*.atmo.{yml,yaml}")).sort!
            raise ValidationError.new("No *.atmo.yml files found under '#{target}'") if files.empty?
            files.each do |f|
              r = Atmo::Recipe.load_file(f)
              recipes << override_atmo_recipe(r, fmt_override, no_include ? false : nil, emit_import ? true : nil)
            end
          elsif Atmo::Recipe::PRESET_NAMES.includes?(target.strip.downcase)
            recipes << Atmo::Recipe.preset(
              target,
              format: fmt_override || Luster::Format::HDR,
              emit_gdshaderinc: !no_include,
              emit_godot_import: emit_import
            )
          else
            raise ValidationError.new("Atmosphere recipe or preset not found: '#{target}'")
          end
        end
      end

      results = recipes.map do |r|
        Atmo::Integrator.bake(r, output_dir: out_dir, include_dir: include_dir, jobs: jobs, res_root: res_root)
      end

      if json_out
        stdout.puts(results.to_json)
      else
        results.each do |res|
          stdout.puts "Baked atmosphere '#{res.name}' (#{res.format}) -> #{res.transmittance_path}, #{res.multiscatter_path} (#{format_bytes(res.total_disk_bytes)}, #{res.elapsed_ms}ms)"
          if inc = res.include_path
            stdout.puts "  include: #{inc}"
          end
        end
      end
      0
    end

    private def self.run_volume(args : Array(String), stdout : IO) : Int32
      out_dir = "./out"
      include_dir : String? = nil
      no_include = false
      no_lut = false
      preset_opt : String? = nil
      mesh_opt : String? = nil
      exclude_materials = [] of String
      padding_opt : Float64? = nil
      mode_opt : String? = nil
      size_opt : String? = nil
      format_opt : String? = nil
      emit_import = false
      res_root : String? = nil
      jobs = Parallel.default_jobs
      json_out = false

      positional, help_shown = parse_options(args, stdout) do |p|
        p.banner = "Usage: prism vol [RECIPE_OR_PRESET] [-o OUT_DIR] [options]"
        p.on("-o DIR", "--out DIR", "Output volume directory (default ./out)") { |v| out_dir = v }
        p.on("--preset NAME", "Source 3D preset (e.g., nebula_volume)") { |v| preset_opt = v }
        p.on("--mesh PATH", "Source uncompressed .glb/.gltf mesh to voxelize for crevice occlusion") { |v| mesh_opt = v }
        p.on("--exclude-material GLOB", "Exclude matching mesh material names during voxelization (repeatable)") { |v| exclude_materials << v }
        p.on("--padding F", "Relative AABB padding fraction for mesh voxelization (default 0.05)") { |v| padding_opt = v.to_f64 }
        p.on("--mode MODE", "Lighting mode: six_axis or bent_ao") { |v| mode_opt = v }
        p.on("--size WxHxD", "Override output dimensions (WxHxD)") { |v| size_opt = v }
        p.on("--format FMT", "Volume format: png or ktx2") { |v| format_opt = v }
        p.on("--emit-include DIR", "Write matching .gdshaderinc helper into DIR") { |v| include_dir = v }
        p.on("--no-include", "Skip writing .gdshaderinc helper") { no_include = true }
        p.on("--no-lut", "Skip writing dual-lobe scatter LUT") { no_lut = true }
        p.on("--emit-import", "Write Godot 4 .import sidecars") { emit_import = true }
        p.on("--res-root DIR", "Godot project root for res:// paths in .import") { |v| res_root = v }
        p.on("-j N", "--jobs N", "Worker count") { |v| jobs = Math.max(1, v.to_i32) }
        p.on("--json", "Emit JSON output") { json_out = true }
      end
      return 0 if help_shown

      mode_val = mode_opt
      padding_val = padding_opt
      fmt_override = format_opt.try { |s| Luster::Format.parse(s) }
      dims_override = size_opt.try do |s|
        d = Bake::Recipe.parse_dimensions(s)
        raise ValidationError.new("Volume --size must be WxHxD (got '#{s}')") unless d.size == 3
        d
      end

      recipes = [] of Volume::Recipe
      if mpath = mesh_opt
        out_dims = dims_override || [32, 32, 32]
        mname = File.basename(mpath, File.extname(mpath))
        recipes << Volume::Recipe.new(
          name: mname,
          source_mesh: mpath,
          exclude_materials: exclude_materials,
          voxel_padding: padding_val || 0.05,
          source_dimensions: out_dims,
          output_dimensions: out_dims,
          mode: mode_val || "six_axis",
          format: fmt_override || Luster::Format::PNG,
          emit_scatter_lut: false,
          emit_gdshaderinc: !no_include,
          emit_godot_import: emit_import
        )
      elsif pname = preset_opt
        src_dims = Bake::Presets.default_dimensions(pname)
        recipes << Volume::Recipe.new(
          name: pname,
          preset: pname,
          source_dimensions: src_dims,
          output_dimensions: dims_override || [32, 32, 32],
          mode: mode_val || "six_axis",
          format: fmt_override || Luster::Format::PNG,
          emit_scatter_lut: !no_lut,
          emit_gdshaderinc: !no_include,
          emit_godot_import: emit_import
        )
      elsif positional.empty?
        raise ValidationError.new("Specify a *.vol.yml recipe path/directory, --preset NAME, or --mesh PATH")
      else
        positional.each do |target|
          if File.file?(target)
            r = Volume::Recipe.load_file(target)
            recipes << override_volume_recipe(r, dims_override, mode_val, fmt_override, no_lut ? false : nil, no_include ? false : nil, emit_import ? true : nil, exclude_materials, padding_val)
          elsif Dir.exists?(target)
            files = Dir.glob(File.join(target, "**", "*.vol.{yml,yaml}")).sort!
            raise ValidationError.new("No *.vol.yml files found under '#{target}'") if files.empty?
            files.each do |f|
              r = Volume::Recipe.load_file(f)
              recipes << override_volume_recipe(r, dims_override, mode_val, fmt_override, no_lut ? false : nil, no_include ? false : nil, emit_import ? true : nil, exclude_materials, padding_val)
            end
          elsif Bake::Presets.exists?(target)
            src_dims = Bake::Presets.default_dimensions(target)
            recipes << Volume::Recipe.new(
              name: target.strip.downcase,
              preset: target,
              source_dimensions: src_dims,
              output_dimensions: dims_override || [32, 32, 32],
              mode: mode_val || "six_axis",
              format: fmt_override || Luster::Format::PNG,
              emit_scatter_lut: !no_lut,
              emit_gdshaderinc: !no_include,
              emit_godot_import: emit_import
            )
          else
            raise ValidationError.new("Volume recipe or preset not found: '#{target}'")
          end
        end
      end

      results = recipes.map do |r|
        Volume::Baker.bake(r, output_dir: out_dir, include_dir: include_dir, jobs: jobs, res_root: res_root, source_root: res_root)
      end

      if json_out
        stdout.puts(results.to_json)
      else
        results.each do |res|
          dim_str = res.output_dimensions.join("x")
          stdout.puts "Baked volume '#{res.name}' (#{res.mode}, #{dim_str}) -> #{res.output_paths.join(", ")} (#{format_bytes(res.total_disk_bytes)}, BC7=#{format_bytes(res.bc7_vram_bytes)}, #{res.elapsed_ms}ms)"
          if lp = res.scatter_lut_path
            stdout.puts "  lut:     #{lp}"
          end
          if inc = res.include_path
            stdout.puts "  include: #{inc}"
          end
        end
      end
      0
    end

    private def self.run_lut(args : Array(String), stdout : IO) : Int32
      out_dir = "./out"
      preset_opt : String? = nil
      size_opt : Int32? = nil
      layout_opt : String? = nil
      bit_depth_opt : Int32? = nil
      emit_import = false
      res_root_opt : String? = nil
      jobs = Parallel.default_jobs
      json_out = false

      positional, help_shown = parse_options(args, stdout) do |p|
        p.banner = "Usage: prism lut [RECIPE_CUBE_OR_PRESET] [-o OUT_DIR] [options]"
        p.on("-o DIR", "--out DIR", "Output LUT directory (default ./out)") { |v| out_dir = v }
        p.on("--preset NAME", "Built-in LUT preset (#{Lut::Presets::NAMES.join(", ")})") { |v| preset_opt = v }
        p.on("--size N", "LUT cube size 2..65 (default 32)") { |v| size_opt = v.to_i32 }
        p.on("--layout LAYOUT", "Output layout: 3d_strip, 3d_grid, or 2d_strip") { |v| layout_opt = v }
        p.on("--bit-depth BITS", "PNG bit depth: 8 or 16") { |v| bit_depth_opt = v.to_i32 }
        p.on("--emit-import", "Write Godot 4 .import sidecars") { emit_import = true }
        p.on("--res-root DIR", "Godot project root for res:// paths in .import") { |v| res_root_opt = v }
        p.on("-j N", "--jobs N", "Worker count") { |v| jobs = Math.max(1, v.to_i32) }
        p.on("--json", "Emit JSON output") { json_out = true }
      end
      return 0 if help_shown

      preset_val = preset_opt
      size_val = size_opt
      layout_val = layout_opt
      depth_val = bit_depth_opt
      res_root_val = res_root_opt

      recipes = [] of Lut::Recipe
      if pname = preset_val
        recipes << Lut::Recipe.preset(
          pname,
          size: size_val || 32,
          layout: layout_val || "3d_strip",
          bit_depth: depth_val || 8,
          emit_godot_import: emit_import
        )
      elsif positional.empty?
        raise ValidationError.new("Specify a *.lut.yml / *.cube path or --preset NAME")
      else
        positional.each do |target|
          if File.file?(target)
            Lut::Recipe.load_file(target).each do |r|
              recipes << override_lut_recipe(r, size_val, layout_val, depth_val, emit_import ? true : nil)
            end
          elsif Dir.exists?(target)
            files = (Dir.glob(File.join(target, "**", "*.lut.{yml,yaml}")) + Dir.glob(File.join(target, "**", "*.cube"))).uniq!.sort!
            raise ValidationError.new("No *.lut.yml or *.cube files found under '#{target}'") if files.empty?
            files.each do |f|
              Lut::Recipe.load_file(f).each do |r|
                recipes << override_lut_recipe(r, size_val, layout_val, depth_val, emit_import ? true : nil)
              end
            end
          elsif Lut::Presets.exists?(target)
            recipes << Lut::Recipe.preset(
              target,
              size: size_val || 32,
              layout: layout_val || "3d_strip",
              bit_depth: depth_val || 8,
              emit_godot_import: emit_import
            )
          else
            raise ValidationError.new("LUT recipe, .cube file, or preset not found: '#{target}'")
          end
        end
      end

      results = recipes.map { |r| Lut::Baker.bake(r, output_dir: out_dir, jobs: jobs, res_root: res_root_val) }

      if json_out
        stdout.puts(results.to_json)
      else
        results.each do |res|
          stdout.puts "Baked LUT '#{res.name}' (#{res.size}^3, #{res.layout}) -> #{res.output_path} (#{format_bytes(res.disk_bytes)}, #{res.elapsed_ms}ms)"
        end
      end
      0
    end

    private def self.run_ibl(args : Array(String), stdout : IO) : Int32
      out_dir = "./out"
      include_opt : String? = nil
      no_include = false
      emit_brdf = false
      preset_opt : String? = nil
      format_opt : String? = nil
      ktx2_mode_opt : String? = nil
      ktx2_quality_opt : Int32? = nil
      emit_sky_cubemap = false
      sky_face_size_opt : Int32? = nil
      no_sky_mips = false
      emit_import = false
      res_root_opt : String? = nil
      jobs = Parallel.default_jobs
      json_out = false

      positional, help_shown = parse_options(args, stdout) do |p|
        p.banner = "Usage: prism ibl [RECIPE_OR_PRESET] [-o OUT_DIR] [options]"
        p.on("-o DIR", "--out DIR", "Output IBL directory (default ./out)") { |v| out_dir = v }
        p.on("--preset NAME", "Built-in sky IBL preset (#{IBL::Recipe::PRESET_NAMES.join(", ")})") { |v| preset_opt = v }
        p.on("--format FMT", "Output format: hdr or ktx2") { |v| format_opt = v }
        p.on("--ktx2-mode MODE", "HDR KTX2 encoding mode: uastc_hdr_4x4 or uastc_hdr_6x6i") { |v| ktx2_mode_opt = v }
        p.on("--ktx2-quality Q", "HDR KTX2 quality 1..100 (default 85)") { |v| ktx2_quality_opt = v.to_i32 }
        p.on("--emit-brdf-lut", "Bake split-sum GGX BRDF integration LUT") { emit_brdf = true }
        p.on("--emit-sky-cubemap", "Bake 6-face procedural/converted HDR skybox cubemap KTX2") { emit_sky_cubemap = true }
        p.on("--sky-face-size N", "Sky cubemap face resolution in pixels (default 1024)") { |v| sky_face_size_opt = v.to_i32 }
        p.on("--no-sky-mips", "Skip generating mipmaps on the sky cubemap") { no_sky_mips = true }
        p.on("--emit-include DIR", "Write matching .gdshaderinc helper into DIR") { |v| include_opt = v }
        p.on("--no-include", "Skip writing .gdshaderinc helper") { no_include = true }
        p.on("--emit-import", "Write Godot 4 .import sidecars") { emit_import = true }
        p.on("--res-root DIR", "Godot project root for res:// paths in .import") { |v| res_root_opt = v }
        p.on("-j N", "--jobs N", "Worker count") { |v| jobs = Math.max(1, v.to_i32) }
        p.on("--json", "Emit JSON output") { json_out = true }
      end
      return 0 if help_shown

      fmt_override = format_opt.try { |s| Luster::Format.parse(s) }
      ktx2_mode_override = ktx2_mode_opt.try { |s| Luster::Ktx2Mode.parse(s) }
      ktx2_quality_override = ktx2_quality_opt
      sky_face_size_override = sky_face_size_opt
      preset_val = preset_opt
      include_val = include_opt
      res_root_val = res_root_opt

      recipes = [] of IBL::Recipe
      if pname = preset_val
        recipes << IBL::Recipe.preset(
          pname,
          format: fmt_override || Luster::Format::HDR,
          emit_brdf_lut: emit_brdf,
          emit_gdshaderinc: !no_include,
          emit_godot_import: emit_import,
          ktx2_mode: ktx2_mode_override,
          ktx2_quality: ktx2_quality_override || 85,
          emit_sky_cubemap: emit_sky_cubemap,
          sky_face_size: sky_face_size_override || 1024,
          sky_mips: !no_sky_mips
        )
      elsif positional.empty?
        raise ValidationError.new("Specify an *.ibl.yml recipe path or --preset NAME")
      else
        positional.each do |target|
          if File.file?(target)
            r = IBL::Recipe.load_file(target)
            recipes << override_ibl_recipe(
              r,
              fmt_override,
              emit_brdf ? true : nil,
              no_include ? false : nil,
              emit_import ? true : nil,
              ktx2_mode_override,
              ktx2_quality_override,
              emit_sky_cubemap ? true : nil,
              sky_face_size_override,
              no_sky_mips ? false : nil
            )
          elsif Dir.exists?(target)
            files = Dir.glob(File.join(target, "**", "*.ibl.{yml,yaml}")).sort!
            raise ValidationError.new("No *.ibl.yml files found under '#{target}'") if files.empty?
            files.each do |f|
              r = IBL::Recipe.load_file(f)
              recipes << override_ibl_recipe(
                r,
                fmt_override,
                emit_brdf ? true : nil,
                no_include ? false : nil,
                emit_import ? true : nil,
                ktx2_mode_override,
                ktx2_quality_override,
                emit_sky_cubemap ? true : nil,
                sky_face_size_override,
                no_sky_mips ? false : nil
              )
            end
          elsif IBL::Recipe::PRESET_NAMES.includes?(target.strip.downcase)
            recipes << IBL::Recipe.preset(
              target,
              format: fmt_override || Luster::Format::HDR,
              emit_brdf_lut: emit_brdf,
              emit_gdshaderinc: !no_include,
              emit_godot_import: emit_import,
              ktx2_mode: ktx2_mode_override,
              ktx2_quality: ktx2_quality_override || 85,
              emit_sky_cubemap: emit_sky_cubemap,
              sky_face_size: sky_face_size_override || 1024,
              sky_mips: !no_sky_mips
            )
          else
            raise ValidationError.new("IBL recipe or preset not found: '#{target}'")
          end
        end
      end

      results = recipes.map do |r|
        IBL::Baker.bake(r, output_dir: out_dir, include_dir: include_val, jobs: jobs, res_root: res_root_val, source_root: res_root_val)
      end

      if json_out
        stdout.puts(results.to_json)
      else
        results.each do |res|
          stdout.puts "Baked IBL '#{res.name}' (#{res.format}) -> #{res.irradiance_path}, #{res.radiance_path} (#{format_bytes(res.total_disk_bytes)}, #{res.elapsed_ms}ms)"
          if sp = res.sky_cubemap_path
            stdout.puts "  sky:     #{sp}"
          end
          if bp = res.brdf_lut_path
            stdout.puts "  brdf:    #{bp}"
          end
          if inc = res.include_path
            stdout.puts "  include: #{inc}"
          end
        end
      end
      0
    end

    private def self.run_shader(args : Array(String), stdout : IO) : Int32
      if args.empty? || args.first == "-h" || args.first == "--help"
        stdout.puts "Usage: prism shader cook <input_file_or_dir> -o <output_file_or_dir> [options]"
        return 0
      end

      sub = args.first
      rest = args[1..]
      unless sub == "cook"
        raise ValidationError.new("Unknown shader subcommand '#{sub}' (expected 'cook')")
      end

      out_target : String? = nil
      include_paths = [] of String
      defines = {} of String => String
      specialize = {} of String => Bool
      strip_dead = true
      minify = false
      jobs = Parallel.default_jobs
      json_out = false

      positional, help_shown = parse_options(rest, stdout) do |p|
        p.banner = "Usage: prism shader cook <input> -o <output> [options]"
        p.on("-o PATH", "--out PATH", "Output file or directory") { |v| out_target = v }
        p.on("-I DIR", "--include DIR", "Include search directory") { |v| include_paths << v }
        p.on("-D KV", "--define KV", "Define override KEY=VAL (comma-separated or repeated)") do |v|
          parse_kv_pairs(v).each { |k, val| defines[k] = val }
        end
        p.on("-S KV", "--specialize KV", "Specialize uniform bool FLAG=true|false (comma-separated or repeated)") do |v|
          parse_kv_pairs(v).each { |k, val| specialize[k] = parse_bool_str(val, k) }
        end
        p.on("--no-strip-dead", "Disable unreachable helper tree-shaking") { strip_dead = false }
        p.on("--minify", "Strip comments and excess blank lines") { minify = true }
        p.on("-j N", "--jobs N", "Worker count") { |v| jobs = Math.max(1, v.to_i32) }
        p.on("--json", "Emit JSON output") { json_out = true }
      end
      return 0 if help_shown

      raise ValidationError.new("Specify an input shader file or directory") if positional.empty?
      out_path = out_target
      raise ValidationError.new("Specify output path via -o / --out") unless out_path

      opts = Shader::CookOptions.new(
        include_paths: include_paths,
        defines: defines,
        specialize_uniforms: specialize,
        strip_dead_helpers: strip_dead,
        minify: minify
      )

      pairs = [] of {String, String}
      positional.each do |inp|
        abs_in = File.expand_path(inp)
        if File.file?(abs_in)
          dest = Dir.exists?(out_path) ? File.join(File.expand_path(out_path), File.basename(abs_in)) : File.expand_path(out_path)
          pairs << {abs_in, dest}
        elsif Dir.exists?(abs_in)
          abs_out = File.expand_path(out_path)
          Shader::Analyzer.collect_files([abs_in]).each do |f|
            rel = f.sub(abs_in.rstrip('/') + "/", "")
            pairs << {f, File.join(abs_out, rel)}
          end
        else
          raise ShaderError.new("Shader input not found: '#{inp}'")
        end
      end

      results = Parallel.map(pairs, jobs: jobs) do |pair|
        Shader::Cooker.cook_file(pair[0], pair[1], options: opts)
      end

      if json_out
        stdout.puts(results.to_json)
      else
        total_orig = results.sum(&.original_lines)
        total_cooked = results.sum(&.cooked_lines)
        stdout.puts "Cooked #{results.size} shader(s): #{total_orig} -> #{total_cooked} lines"
        results.each do |r|
          next if r.folded_uniforms.empty? && r.stripped_helpers.empty? && r.original_lines == r.cooked_lines
          stdout.puts "  #{File.basename(r.output_path)}: #{r.original_lines}->#{r.cooked_lines} lines (folded=#{r.folded_uniforms.size}, stripped=#{r.stripped_helpers.size})"
        end
      end
      0
    end

    private def self.run_check(args : Array(String), stdout : IO) : Int32
      opts = Shader::CheckOptions.new
      validate_godot = false
      godot_bin_opt : String? = nil
      res_root_opt : String? = nil
      jobs = Parallel.default_jobs
      json_out = false

      positional, help_shown = parse_options(args, stdout) do |p|
        p.banner = "Usage: prism check <path...> [options]"
        p.on("--target TARGET", "Target engine: godot4 or generic") { |v| opts.target = Luster::Target.parse(v) }
        p.on("--profile PROFILE", "Check profile: desktop, mobile, or hdr") do |v|
          opts.profile = v.strip.downcase
          if opts.profile == "mobile"
            opts.warn_discard_on_mobile = true
            opts.warn_screen_texture_on_mobile = true
            opts.warn_depth_texture_on_mobile = true
          elsif opts.profile == "hdr"
            opts.check_hdr_output = true
          end
        end
        p.on("--max-instance-uniforms N", "Max instance uniforms (default 16)") { |v| opts.max_instance_uniforms = v.to_i32 }
        p.on("--warn-instance-uniforms N", "Warn threshold for instance uniforms (default 12)") { |v| opts.warn_instance_uniforms = v.to_i32 }
        p.on("--max-uniforms N", "Max total uniforms") { |v| opts.max_uniforms = v.to_i32 }
        p.on("--max-samplers N", "Max texture samplers") { |v| opts.max_samplers = v.to_i32 }
        p.on("--max-sampler3d N", "Max sampler3D uniforms") { |v| opts.max_sampler3d = v.to_i32 }
        p.on("--max-varyings N", "Max varyings") { |v| opts.max_varyings = v.to_i32 }
        p.on("--max-loop N", "Max single loop iterations") { |v| opts.max_loop_iterations = v.to_i32 }
        p.on("--max-nested-loop N", "Max nested loop iteration product") { |v| opts.max_nested_loop_product = v.to_i32 }
        p.on("--max-discards N", "Max discard statements") { |v| opts.max_discards = v.to_i32 }
        p.on("--warn-mobile-discard", "Warn on fragment discard statements") { opts.warn_discard_on_mobile = true }
        p.on("--warn-mobile-screen-texture", "Warn on hint_screen_texture usage") { opts.warn_screen_texture_on_mobile = true }
        p.on("--warn-mobile-depth-texture", "Warn on hint_depth_texture usage on mobile TBDR GPUs") { opts.warn_depth_texture_on_mobile = true }
        p.on("--check-hdr-output", "Warn on [0.0, 1.0] clamps of EMISSION/COLOR for Godot 4.7 HDR Output") { opts.check_hdr_output = true }
        p.on("--forbid-baked-branch", "Error if unspecialized use_baked_* flags exist") { opts.forbid_runtime_baked_branch = true }
        p.on("--forbid-duplicate-helpers", "Warn on duplicate helper function bodies across shaders") { opts.forbid_duplicate_helpers = true }
        p.on("--require-uniform NAME", "Require a uniform declaration (repeatable)") do |v|
          name = v.strip
          opts.require_uniforms << name unless name.empty? || opts.require_uniforms.includes?(name)
        end
        p.on("--require-global-uniform NAME", "Require a global uniform declaration (repeatable)") do |v|
          name = v.strip
          opts.require_global_uniforms << name unless name.empty? || opts.require_global_uniforms.includes?(name)
        end
        p.on("--validate-godot", "Validate shaders against headless Godot 4 compiler") { validate_godot = true }
        p.on("--godot-bin PATH", "Path to Godot 4 binary for --validate-godot") { |v| godot_bin_opt = v; validate_godot = true }
        p.on("--res-root DIR", "Godot project root for --validate-godot") { |v| res_root_opt = v }
        p.on("--strict", "Treat warnings as check failures (exit code 2)") { opts.strict = true }
        p.on("-j N", "--jobs N", "Worker count") { |v| jobs = Math.max(1, v.to_i32) }
        p.on("--json", "Emit JSON report") { json_out = true }
      end
      return 0 if help_shown
      raise ValidationError.new("Specify one or more shader files or directories to check") if positional.empty?

      res_root_val = res_root_opt
      godot_bin_val = godot_bin_opt
      report = Shader::Checker.check_paths(positional, options: opts, jobs: jobs)
      if validate_godot
        paths = Shader::Analyzer.collect_files(positional)
        godot_issues = Shader::GodotValidator.validate(
          paths,
          project_root: res_root_val || ".",
          godot_bin: godot_bin_val
        )
        unless godot_issues.empty?
          merged_issues = report.issues + godot_issues
          errors = merged_issues.count(&.severity.error?)
          warnings = merged_issues.count(&.severity.warning?)
          passed = errors == 0 && (!opts.strict? || warnings == 0)
          report = Shader::CheckReport.new(
            files_checked: report.files_checked,
            passed: passed,
            error_count: errors,
            warning_count: warnings,
            metrics: report.metrics,
            issues: merged_issues
          )
        end
      end

      if json_out
        stdout.puts(report.to_json)
      else
        report.issues.each do |issue|
          tag = issue.severity.error? ? "ERROR" : "WARN "
          stdout.puts "[#{tag}] #{issue.rule} (#{issue.path}): #{issue.message}"
        end
        status = report.passed? ? "PASSED" : "FAILED"
        stdout.puts "Checked #{report.files_checked} shader(s): #{report.error_count} error(s), #{report.warning_count} warning(s) -> #{status}"
      end

      report.passed? ? 0 : 2
    end

    private def self.run_inspect(args : Array(String), stdout : IO) : Int32
      jobs = Parallel.default_jobs
      json_out = false

      positional, help_shown = parse_options(args, stdout) do |p|
        p.banner = "Usage: prism inspect <path...> [--jobs N] [--json]"
        p.on("-j N", "--jobs N", "Worker count") { |v| jobs = Math.max(1, v.to_i32) }
        p.on("--json", "Emit JSON metrics") { json_out = true }
      end
      return 0 if help_shown
      raise ValidationError.new("Specify one or more shader files or directories to inspect") if positional.empty?

      metrics = Shader::Analyzer.analyze_many(positional, jobs: jobs)

      if json_out
        stdout.puts({
          total_shaders:        metrics.size,
          total_lines:          metrics.sum(&.lines),
          total_bytes:          metrics.sum(&.bytes),
          baked_branch_shaders: metrics.count { |m| !m.use_baked_flags.empty? },
          shaders:              metrics,
        }.to_json)
      else
        stdout.puts "Inspecting #{metrics.size} shader(s) (#{metrics.sum(&.lines)} lines, #{format_bytes(metrics.sum(&.bytes))}):"
        metrics.sort_by { |m| -m.lines }.each do |m|
          tags = m.use_baked_flags.dup
          tags << "stencil" if m.uses_stencil?
          tags << "hdr_clamp" if m.uses_hdr_output_clamp?
          flags = tags.empty? ? "" : " [#{tags.join(",")}]"
          stdout.puts "  %-36s %4d lines  inst=%2d  samp=%2d  nest=%3d  disc=%2d%s" % [
            File.basename(m.path), m.lines, m.instance_uniforms, m.samplers, m.max_nested_loop_product, m.discards, flags,
          ]
        end
      end
      0
    end

    private def self.parse_options(args : Array(String), stdout : IO, & : OptionParser ->) : {Array(String), Bool}
      help_shown = false
      parser = OptionParser.new do |p|
        yield p
        p.on("-h", "--help", "Show help") do
          stdout.puts(p)
          help_shown = true
        end
      end
      positional = parse_with_positionals(parser, args)
      {positional, help_shown}
    end

    private def self.parse_with_positionals(parser : OptionParser, args : Array(String)) : Array(String)
      positional = [] of String
      parser.unknown_args do |unknown|
        unknown.each do |arg|
          if arg.starts_with?("-")
            raise OptionParser::InvalidOption.new(arg)
          end
          positional << arg
        end
      end
      parser.parse(args)
      positional
    end

    private def self.resolve_bake_format(format_opt : String?, bit_depth_opt : Int32?) : {Luster::Format?, Int32?}
      return {nil, bit_depth_opt} unless format_opt
      case format_opt.strip.downcase
      when "png16"
        {Luster::Format::PNG, bit_depth_opt || 16}
      else
        {Luster::Format.parse(format_opt), bit_depth_opt}
      end
    end

    private def self.override_bake_recipe(
      base : Bake::Recipe,
      dims : Array(Int32)?,
      fmt : Luster::Format?,
      depth : Int32?,
      emit_import : Bool,
    ) : Bake::Recipe
      return base if dims.nil? && fmt.nil? && depth.nil? && !emit_import
      Bake::Recipe.new(
        name: base.name,
        preset: base.preset,
        dimensions: dims || base.dimensions,
        format: fmt || base.format,
        bit_depth: depth || base.bit_depth,
        slice_layout: dims ? nil : base.slice_layout,
        emit_godot_import: emit_import || base.emit_godot_import?,
        vram_compress: base.vram_compress?,
        mipmaps: base.mipmaps?,
        channels: base.channels,
        output: base.output
      )
    end

    private def self.override_atmo_recipe(
      base : Atmo::Recipe,
      fmt : Luster::Format?,
      emit_inc : Bool?,
      emit_imp : Bool?,
    ) : Atmo::Recipe
      return base if fmt.nil? && emit_inc.nil? && emit_imp.nil?
      Atmo::Recipe.new(
        name: base.name,
        planet_radius_km: base.planet_radius_km,
        atmosphere_height_km: base.atmosphere_height_km,
        rayleigh_scattering: base.rayleigh_scattering,
        rayleigh_scale_height_km: base.rayleigh_scale_height_km,
        mie_scattering: base.mie_scattering,
        mie_extinction: base.mie_extinction,
        mie_scale_height_km: base.mie_scale_height_km,
        mie_g: base.mie_g,
        ozone_absorption: base.ozone_absorption,
        ozone_center_km: base.ozone_center_km,
        ozone_width_km: base.ozone_width_km,
        ground_albedo: base.ground_albedo,
        transmittance_size: base.transmittance_size,
        multiscatter_size: base.multiscatter_size,
        format: fmt || base.format,
        emit_gdshaderinc: emit_inc.nil? ? base.emit_gdshaderinc? : emit_inc,
        emit_godot_import: emit_imp.nil? ? base.emit_godot_import? : emit_imp
      )
    end

    private def self.override_volume_recipe(
      base : Volume::Recipe,
      dims : Array(Int32)?,
      mode : String?,
      fmt : Luster::Format?,
      emit_lut : Bool?,
      emit_inc : Bool?,
      emit_imp : Bool?,
      exclude_materials : Array(String) = [] of String,
      voxel_padding : Float64? = nil,
    ) : Volume::Recipe
      return base if dims.nil? && mode.nil? && fmt.nil? && emit_lut.nil? && emit_inc.nil? && emit_imp.nil? && exclude_materials.empty? && voxel_padding.nil?
      merged_excl = exclude_materials.empty? ? base.exclude_materials : (base.exclude_materials + exclude_materials).uniq
      out_dims = dims || base.output_dimensions
      src_dims = (base.source_mesh && dims) ? dims : base.source_dimensions
      Volume::Recipe.new(
        name: base.name,
        source_volume: base.source_volume,
        preset: base.preset,
        source_mesh: base.source_mesh,
        exclude_materials: merged_excl,
        voxel_padding: voxel_padding || base.voxel_padding,
        shell_thickness: base.shell_thickness,
        ray_bias_voxels: base.ray_bias_voxels,
        wrap_mode: base.wrap_mode,
        source_dimensions: src_dims,
        source_slice_layout: base.source_slice_layout,
        output_dimensions: out_dims,
        output_slice_layout: dims ? nil : base.output_slice_layout,
        mode: mode || base.mode,
        density_weights: base.density_weights,
        erosion_weight: base.erosion_weight,
        detail_weight: base.detail_weight,
        density_threshold: base.density_threshold,
        sigma_t: base.sigma_t,
        march_steps: base.march_steps,
        march_distance: base.march_distance,
        ao_rays: base.ao_rays,
        ao_steps: base.ao_steps,
        ao_distance: base.ao_distance,
        multiscatter_sigma_scale: base.multiscatter_sigma_scale,
        hg_forward_g: base.hg_forward_g,
        hg_back_g: base.hg_back_g,
        hg_blend: base.hg_blend,
        scatter_lut_size: base.scatter_lut_size,
        format: fmt || base.format,
        emit_scatter_lut: emit_lut.nil? ? base.emit_scatter_lut? : emit_lut,
        emit_gdshaderinc: emit_inc.nil? ? base.emit_gdshaderinc? : emit_inc,
        emit_godot_import: emit_imp.nil? ? base.emit_godot_import? : emit_imp,
        vram_compress: base.vram_compress?
      )
    end

    private def self.override_lut_recipe(
      base : Lut::Recipe,
      size : Int32?,
      layout : String?,
      bit_depth : Int32?,
      emit_imp : Bool?,
    ) : Lut::Recipe
      return base if size.nil? && layout.nil? && bit_depth.nil? && emit_imp.nil?
      Lut::Recipe.new(
        name: base.name,
        preset: base.preset,
        source_cube: base.source_cube,
        size: size || base.size,
        layout: layout || base.layout,
        format: base.format,
        bit_depth: bit_depth || base.bit_depth,
        emit_godot_import: emit_imp.nil? ? base.emit_godot_import? : emit_imp,
        grade: base.grade,
        output: base.output
      )
    end

    private def self.override_ibl_recipe(
      base : IBL::Recipe,
      fmt : Luster::Format?,
      emit_brdf : Bool?,
      emit_inc : Bool?,
      emit_imp : Bool?,
      ktx2_mode : Luster::Ktx2Mode? = nil,
      ktx2_quality : Int32? = nil,
      emit_sky_cubemap : Bool? = nil,
      sky_face_size : Int32? = nil,
      sky_mips : Bool? = nil,
    ) : IBL::Recipe
      return base if fmt.nil? && emit_brdf.nil? && emit_inc.nil? && emit_imp.nil? && ktx2_mode.nil? && ktx2_quality.nil? && emit_sky_cubemap.nil? && sky_face_size.nil? && sky_mips.nil?
      IBL::Recipe.new(
        name: base.name,
        preset: base.preset,
        source_sky: base.source_sky,
        source_width: base.source_width,
        source_height: base.source_height,
        irradiance_width: base.irradiance_width,
        irradiance_height: base.irradiance_height,
        radiance_width: base.radiance_width,
        radiance_height: base.radiance_height,
        radiance_samples: base.radiance_samples,
        radiance_roughness: base.radiance_roughness,
        brdf_size: base.brdf_size,
        brdf_samples: base.brdf_samples,
        format: fmt || base.format,
        ktx2_mode: ktx2_mode || base.ktx2_mode,
        ktx2_quality: ktx2_quality || base.ktx2_quality,
        emit_brdf_lut: emit_brdf.nil? ? base.emit_brdf_lut? : emit_brdf,
        emit_gdshaderinc: emit_inc.nil? ? base.emit_gdshaderinc? : emit_inc,
        emit_godot_import: emit_imp.nil? ? base.emit_godot_import? : emit_imp,
        emit_sky_cubemap: emit_sky_cubemap.nil? ? base.emit_sky_cubemap? : emit_sky_cubemap,
        sky_face_size: sky_face_size || base.sky_face_size,
        sky_mips: sky_mips.nil? ? base.sky_mips? : sky_mips,
        sky_format: base.sky_format,
        sky_ktx2_mode: base.sky_ktx2_mode,
        star_density_scale: base.star_density_scale,
        nebula_primary: base.nebula_primary,
        nebula_secondary: base.nebula_secondary,
        nebula_intensity: base.nebula_intensity,
        dust_lane_strength: base.dust_lane_strength,
        planet_bounce_color: base.planet_bounce_color,
        star_dir: base.star_dir,
        star_color: base.star_color,
        star_energy: base.star_energy,
        sky_seed: base.sky_seed
      )
    end

    private def self.parse_kv_pairs(raw : String) : Array({String, String})
      raw.split(',', remove_empty: true).map do |entry|
        eq = entry.index('=')
        raise ValidationError.new("Expected KEY=VALUE pair (got '#{entry}')") unless eq
        {entry[0...eq].strip, entry[(eq + 1)..].strip}
      end
    end

    private def self.parse_bool_str(val : String, key : String) : Bool
      case val.strip.downcase
      when "true", "1", "yes", "on"  then true
      when "false", "0", "no", "off" then false
      else
        raise ValidationError.new("Expected boolean for '#{key}' (got '#{val}')")
      end
    end

    private def self.format_bytes(bytes : Int64) : String
      if bytes >= 1_048_576_i64
        "#{(bytes / 1_048_576.0).round(2)} MB"
      elsif bytes >= 1024_i64
        "#{(bytes / 1024.0).round(1)} KB"
      else
        "#{bytes} B"
      end
    end

    private def self.starter_bakes_yaml : String
      <<-YAML
        emit_godot_import: true
        format: png
        textures:
          - name: vfx_noise
            preset: vfx_noise
            dimensions: [512, 512]
          - name: hyperspace
            preset: hyperspace
            dimensions: [512, 512]
          - name: molten_crust
            preset: molten_crust
            dimensions: [512, 512]
          - name: micro_detail
            preset: micro_detail
            dimensions: [256, 256]
          - name: cloud_shape
            preset: cloud_shape
            dimensions: [512, 512]
          - name: cloud_lighting
            preset: cloud_lighting
            dimensions: [512, 512]
          - name: nebula_volume
            preset: nebula_volume
            dimensions: [64, 64, 64]
            slice_layout: [8, 8]
          - name: planet_detail
            preset: planet_detail
            dimensions: [512, 512]
        YAML
    end

    private def self.starter_atmo_yaml : String
      <<-YAML
        name: earthlike
        preset: earthlike
        format: hdr
        emit_gdshaderinc: true
        emit_godot_import: true
        transmittance_size: [256, 64]
        multiscatter_size: [32, 32]
        YAML
    end
  end
end
