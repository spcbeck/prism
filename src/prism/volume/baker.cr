require "json"
require "luster"
require "../parallel"
require "../math/noise"
require "../bake/godot_import"
require "../bake/presets"
require "./mesh_loader"
require "./voxelizer"
require "./recipe"

module Prism
  module Volume
    struct VolumeResult
      include JSON::Serializable

      getter name : String
      getter mode : String
      getter output_dimensions : Array(Int32)
      getter output_paths : Array(String)
      getter scatter_lut_path : String?
      getter include_path : String?
      getter import_paths : Array(String)
      getter total_disk_bytes : Int64
      getter bc7_vram_bytes : Int64
      getter astc_vram_bytes : Int64
      getter bounds_min : Array(Float64)?
      getter bounds_max : Array(Float64)?
      getter elapsed_ms : Float64

      def initialize(
        @name : String,
        @mode : String,
        @output_dimensions : Array(Int32),
        @output_paths : Array(String),
        @scatter_lut_path : String?,
        @include_path : String?,
        @import_paths : Array(String),
        @total_disk_bytes : Int64,
        @bc7_vram_bytes : Int64,
        @astc_vram_bytes : Int64,
        @elapsed_ms : Float64,
        @bounds_min : Array(Float64)? = nil,
        @bounds_max : Array(Float64)? = nil,
      )
      end
    end

    # Offline multi-core 3D volumetric Beer-Lambert raymarcher and dual-lobe scattering LUT baker.
    module Baker
      PHASE_SCALE     = 2.0
      POWDER_SCALE    = 2.5
      SCATTER_TAU_MAX = 4.0
      FOUR_PI         = 4.0 * ::Math::PI
      GOLDEN_ANGLE    = ::Math::PI * (3.0 - ::Math.sqrt(5.0))

      def self.bake(
        recipe : Recipe,
        output_dir : String,
        include_dir : String? = nil,
        jobs : Int32 = Parallel.default_jobs,
        res_root : String? = nil,
        source_root : String? = nil,
      ) : VolumeResult
        started = Time.instant

        density_grid, bounds_min, bounds_max = build_density_grid(recipe, jobs: jobs, res_root: res_root, source_root: source_root)
        ao_dirs = fibonacci_sphere(recipe.ao_rays)
        ocols, orows = recipe.resolved_output_layout

        images = case recipe.mode
                 when "six_axis"
                   render_six_axis(recipe, density_grid, ao_dirs, jobs)
                 when "bent_ao"
                   render_bent_ao(recipe, density_grid, ao_dirs, jobs)
                 else
                   raise BakeError.new("Unsupported volume mode '#{recipe.mode}'")
                 end

        filenames = recipe.output_volume_filenames
        out_paths = [] of String
        import_paths = [] of String
        total_disk = 0_i64

        images.each_with_index do |image, idx|
          out_path = File.expand_path(filenames[idx], output_dir)
          write_volume_image(out_path, image, recipe.format)
          out_paths << out_path
          total_disk += File.size(out_path).to_i64

          if recipe.emit_godot_import?
            import_paths << Bake::GodotImport.write_3d_texture_import(
              out_path,
              cols: ocols,
              rows: orows,
              vram_compress: recipe.vram_compress?,
              mipmaps: false,
              res_root: res_root
            )
          end
        end

        lut_path : String? = nil
        if recipe.emit_scatter_lut?
          lut_img = render_scatter_lut(recipe)
          lp = File.expand_path(recipe.scatter_lut_filename, output_dir)
          Luster.write(lp, lut_img, format: Luster::Format::PNG, bit_depth: 8, lossless: true, atomic: true)
          lut_path = lp
          total_disk += File.size(lp).to_i64

          if recipe.emit_godot_import?
            import_paths << Bake::GodotImport.write_2d_texture_import(
              lp,
              vram_compress: false,
              mipmaps: false,
              normal_map: false,
              res_root: res_root
            )
          end
        end

        inc_path : String? = nil
        if recipe.emit_gdshaderinc?
          target_inc = include_dir || output_dir
          p = File.expand_path(recipe.include_filename, target_inc)
          Luster.atomic_write(p) { |io| io.print(generate_gdshaderinc(recipe, bounds_min, bounds_max)) }
          inc_path = p
        end

        vol_vram = Luster::VramEstimate.from_dimensions(
          recipe.output_width,
          recipe.output_height,
          has_alpha: true,
          face_count: recipe.output_depth,
          mip_levels: 1
        )
        lut_vram = if recipe.emit_scatter_lut?
                     lw, lh = recipe.scatter_lut_size
                     lw.to_i64 * lh.to_i64 * 4_i64
                   else
                     0_i64
                   end
        bc7_vram = vol_vram.bc7_bytes * images.size + lut_vram
        astc_vram = vol_vram.astc_4x4_bytes * images.size + lut_vram
        elapsed_ms = (Time.instant - started).total_milliseconds.round(2)

        VolumeResult.new(
          name: recipe.name,
          mode: recipe.mode,
          output_dimensions: recipe.output_dimensions,
          output_paths: out_paths,
          scatter_lut_path: lut_path,
          include_path: inc_path,
          import_paths: import_paths,
          total_disk_bytes: total_disk,
          bc7_vram_bytes: bc7_vram,
          astc_vram_bytes: astc_vram,
          elapsed_ms: elapsed_ms,
          bounds_min: bounds_min,
          bounds_max: bounds_max
        )
      end

      def self.sample_density_periodic(
        grid : Slice(Float32),
        sw : Int32,
        sh : Int32,
        sd : Int32,
        u : Float64,
        v : Float64,
        w : Float64,
      ) : Float64
        fu = NoiseMath.fract(u) * sw.to_f64 - 0.5
        fv = NoiseMath.fract(v) * sh.to_f64 - 0.5
        fw = NoiseMath.fract(w) * sd.to_f64 - 0.5

        x0 = fu.floor.to_i32
        y0 = fv.floor.to_i32
        z0 = fw.floor.to_i32

        tx = fu - x0.to_f64
        ty = fv - y0.to_f64
        tz = fw - z0.to_f64

        ix0 = NoiseMath.wrap_int(x0, sw)
        ix1 = NoiseMath.wrap_int(x0 + 1, sw)
        iy0 = NoiseMath.wrap_int(y0, sh)
        iy1 = NoiseMath.wrap_int(y0 + 1, sh)
        iz0 = NoiseMath.wrap_int(z0, sd)
        iz1 = NoiseMath.wrap_int(z0 + 1, sd)

        stride_y = sw
        stride_z = sw * sh

        c000 = grid[iz0 * stride_z + iy0 * stride_y + ix0].to_f64
        c100 = grid[iz0 * stride_z + iy0 * stride_y + ix1].to_f64
        c010 = grid[iz0 * stride_z + iy1 * stride_y + ix0].to_f64
        c110 = grid[iz0 * stride_z + iy1 * stride_y + ix1].to_f64
        c001 = grid[iz1 * stride_z + iy0 * stride_y + ix0].to_f64
        c101 = grid[iz1 * stride_z + iy0 * stride_y + ix1].to_f64
        c011 = grid[iz1 * stride_z + iy1 * stride_y + ix0].to_f64
        c111 = grid[iz1 * stride_z + iy1 * stride_y + ix1].to_f64

        nx00 = NoiseMath.mix(c000, c100, tx)
        nx10 = NoiseMath.mix(c010, c110, tx)
        nx01 = NoiseMath.mix(c001, c101, tx)
        nx11 = NoiseMath.mix(c011, c111, tx)
        nxy0 = NoiseMath.mix(nx00, nx10, ty)
        nxy1 = NoiseMath.mix(nx01, nx11, ty)
        NoiseMath.mix(nxy0, nxy1, tz)
      end

      def self.sample_density_clamped(
        grid : Slice(Float32),
        sw : Int32,
        sh : Int32,
        sd : Int32,
        u : Float64,
        v : Float64,
        w : Float64,
      ) : Float64
        return 0.0 if u < 0.0 || u > 1.0 || v < 0.0 || v > 1.0 || w < 0.0 || w > 1.0

        fu = u * sw.to_f64 - 0.5
        fv = v * sh.to_f64 - 0.5
        fw = w * sd.to_f64 - 0.5

        x0 = fu.floor.to_i32
        y0 = fv.floor.to_i32
        z0 = fw.floor.to_i32

        tx = fu - x0.to_f64
        ty = fv - y0.to_f64
        tz = fw - z0.to_f64

        ix0 = x0.clamp(0, sw - 1)
        ix1 = (x0 + 1).clamp(0, sw - 1)
        iy0 = y0.clamp(0, sh - 1)
        iy1 = (y0 + 1).clamp(0, sh - 1)
        iz0 = z0.clamp(0, sd - 1)
        iz1 = (z0 + 1).clamp(0, sd - 1)

        stride_y = sw
        stride_z = sw * sh

        c000 = grid[iz0 * stride_z + iy0 * stride_y + ix0].to_f64
        c100 = grid[iz0 * stride_z + iy0 * stride_y + ix1].to_f64
        c010 = grid[iz0 * stride_z + iy1 * stride_y + ix0].to_f64
        c110 = grid[iz0 * stride_z + iy1 * stride_y + ix1].to_f64
        c001 = grid[iz1 * stride_z + iy0 * stride_y + ix0].to_f64
        c101 = grid[iz1 * stride_z + iy0 * stride_y + ix1].to_f64
        c011 = grid[iz1 * stride_z + iy1 * stride_y + ix0].to_f64
        c111 = grid[iz1 * stride_z + iy1 * stride_y + ix1].to_f64

        nx00 = NoiseMath.mix(c000, c100, tx)
        nx10 = NoiseMath.mix(c010, c110, tx)
        nx01 = NoiseMath.mix(c001, c101, tx)
        nx11 = NoiseMath.mix(c011, c111, tx)
        nxy0 = NoiseMath.mix(nx00, nx10, ty)
        nxy1 = NoiseMath.mix(nx01, nx11, ty)
        NoiseMath.mix(nxy0, nxy1, tz)
      end

      def self.march_optical_depth(
        grid : Slice(Float32),
        sw : Int32,
        sh : Int32,
        sd : Int32,
        u : Float64,
        v : Float64,
        w : Float64,
        dx : Float64,
        dy : Float64,
        dz : Float64,
        steps : Int32,
        distance : Float64,
        periodic : Bool = true,
        start_bias : Float64 = 0.0,
      ) : Float64
        ds = distance / steps.to_f64
        tau = 0.0
        steps.times do |s|
          t = start_bias + (s.to_f64 + 0.5) * ds
          su = u + dx * t
          sv = v + dy * t
          sw_c = w + dz * t
          dens = if periodic
                   sample_density_periodic(grid, sw, sh, sd, su, sv, sw_c)
                 else
                   sample_density_clamped(grid, sw, sh, sd, su, sv, sw_c)
                 end
          tau += dens * ds
        end
        tau
      end

      def self.march_transmittance(
        grid : Slice(Float32),
        sw : Int32,
        sh : Int32,
        sd : Int32,
        u : Float64,
        v : Float64,
        w : Float64,
        dx : Float64,
        dy : Float64,
        dz : Float64,
        steps : Int32,
        distance : Float64,
        sigma_t : Float64,
        periodic : Bool = true,
        start_bias : Float64 = 0.0,
      ) : Float64
        ::Math.exp(-sigma_t * march_optical_depth(grid, sw, sh, sd, u, v, w, dx, dy, dz, steps, distance, periodic: periodic, start_bias: start_bias))
      end

      private def self.build_density_grid(
        recipe : Recipe,
        jobs : Int32,
        res_root : String?,
        source_root : String?,
      ) : {Slice(Float32), Array(Float64)?, Array(Float64)?}
        sw = recipe.source_width
        sh = recipe.source_height
        sd = recipe.source_depth
        bounds_min : Array(Float64)? = nil
        bounds_max : Array(Float64)? = nil

        if mesh_src = recipe.source_mesh
          mesh_path = resolve_source_path(mesh_src, res_root, source_root, "Source mesh")
          loaded = MeshLoader.load(mesh_path, exclude_materials: recipe.exclude_materials)
          grid, pmin, pmax = Voxelizer.voxelize(
            loaded,
            sw,
            sh,
            sd,
            padding: recipe.voxel_padding,
            shell_thickness: recipe.shell_thickness
          )
          return {grid, pmin.to_a, pmax.to_a}
        end

        grid = Slice(Float32).new(sw * sh * sd, 0.0_f32)
        stride_z = sw * sh

        if src = recipe.source_volume
          path = resolve_source_path(src, res_root, source_root, "Source volume image")
          img = Luster.read(path, color_space: Luster::ColorSpace::Linear)
          cols, rows = recipe.resolved_source_layout
          req_w = sw * cols
          req_h = sh * rows
          if img.width < req_w || img.height < req_h
            raise BakeError.new("Source volume '#{path}' is #{img.width}x#{img.height}, smaller than expected #{req_w}x#{req_h} for #{sw}x#{sh}x#{sd} (#{cols}x#{rows})")
          end

          pix = img.pixels
          img_w = img.width
          Parallel.each_index(sd, jobs: jobs) do |z|
            tile_x = z % cols
            tile_y = z // cols
            base_x = tile_x * sw
            base_y = tile_y * sh
            z_off = z * stride_z

            sh.times do |y|
              src_row = (base_y + y) * img_w
              dst_row = z_off + y * sw
              sw.times do |x|
                p_idx = (src_row + base_x + x) * 4
                r = pix[p_idx].to_f64
                g = pix[p_idx + 1].to_f64
                b = pix[p_idx + 2].to_f64
                a = pix[p_idx + 3].to_f64
                grid[dst_row + x] = compute_voxel_density(recipe, r, g, b, a)
              end
            end
          end
        elsif preset = recipe.preset
          inv_w = 1.0 / sw.to_f64
          inv_h = 1.0 / sh.to_f64
          inv_d = 1.0 / sd.to_f64

          Parallel.each_index(sd, jobs: jobs) do |z|
            w_coord = (z.to_f64 + 0.5) * inv_d
            z_off = z * stride_z
            sh.times do |y|
              v_coord = (y.to_f64 + 0.5) * inv_h
              dst_row = z_off + y * sw
              sw.times do |x|
                u_coord = (x.to_f64 + 0.5) * inv_w
                r, g, b, a = Bake::Presets.eval_3d(preset, u_coord, v_coord, w_coord)
                grid[dst_row + x] = compute_voxel_density(recipe, r, g, b, a)
              end
            end
          end
        else
          raise BakeError.new("Volume recipe '#{recipe.name}' has none of 'source_volume', 'preset', or 'source_mesh'")
        end

        {grid, bounds_min, bounds_max}
      end

      private def self.compute_voxel_density(
        recipe : Recipe,
        r : Float64,
        g : Float64,
        b : Float64,
        a : Float64,
      ) : Float32
        wr, wg, wb, wa = recipe.density_weights
        raw = r * wr + g * wg + b * wb + a * wa -
              (1.0 - b) * recipe.erosion_weight -
              (1.0 - a) * recipe.detail_weight
        NoiseMath.smoothstep(recipe.density_threshold, recipe.density_threshold + 0.50, raw).to_f32
      end

      private def self.resolve_source_path(src : String, res_root : String?, source_root : String?, label : String) : String
        return src if Path[src].absolute? && File.file?(src)
        candidates = [] of String
        candidates << File.expand_path(src, res_root) if res_root
        candidates << File.expand_path(src, source_root) if source_root
        candidates << File.expand_path(src)
        candidates.each do |cand|
          return cand if File.file?(cand)
        end
        raise BakeError.new("#{label} not found: '#{src}' (searched: #{candidates.join(", ")})")
      end

      private def self.fibonacci_sphere(count : Int32) : Array({Float64, Float64, Float64})
        Array({Float64, Float64, Float64}).new(count) do |i|
          z = 1.0 - 2.0 * (i.to_f64 + 0.5) / count.to_f64
          radius = ::Math.sqrt(Math.max(1.0 - z * z, 0.0))
          phi = GOLDEN_ANGLE * i.to_f64
          {::Math.cos(phi) * radius, ::Math.sin(phi) * radius, z}
        end
      end

      private def self.render_six_axis(
        recipe : Recipe,
        grid : Slice(Float32),
        ao_dirs : Array({Float64, Float64, Float64}),
        jobs : Int32,
      ) : Array(Luster::Image)
        sw = recipe.source_width
        sh = recipe.source_height
        sd = recipe.source_depth
        ow = recipe.output_width
        oh = recipe.output_height
        od = recipe.output_depth
        cols, _rows = recipe.resolved_output_layout
        sheet_w = recipe.output_sheet_width
        sheet_h = recipe.output_sheet_height

        img_pos = Luster::Image.new(sheet_w, sheet_h, Luster::ColorSpace::Linear)
        img_neg = Luster::Image.new(sheet_w, sheet_h, Luster::ColorSpace::Linear)
        pix_pos = img_pos.pixels
        pix_neg = img_neg.pixels

        inv_ow = 1.0 / ow.to_f64
        inv_oh = 1.0 / oh.to_f64
        inv_od = 1.0 / od.to_f64
        inv_ao_n = 1.0 / ao_dirs.size.to_f64
        ms_sigma = recipe.sigma_t * recipe.multiscatter_sigma_scale
        periodic = recipe.wrap_mode == "periodic"
        start_bias = recipe.source_mesh ? (recipe.ray_bias_voxels / Math.min(sw, Math.min(sh, sd)).to_f64) : 0.0

        Parallel.each_index(od, jobs: jobs) do |out_z|
          w = (out_z.to_f64 + 0.5) * inv_od
          tile_x = out_z % cols
          tile_y = out_z // cols
          base_x = tile_x * ow
          base_y = tile_y * oh

          oh.times do |out_y|
            v = (out_y.to_f64 + 0.5) * inv_oh
            sheet_row = (base_y + out_y) * sheet_w
            ow.times do |out_x|
              u = (out_x.to_f64 + 0.5) * inv_ow

              tau_xp = march_optical_depth(grid, sw, sh, sd, u, v, w, 1.0, 0.0, 0.0, recipe.march_steps, recipe.march_distance, periodic: periodic, start_bias: start_bias)
              tau_yp = march_optical_depth(grid, sw, sh, sd, u, v, w, 0.0, 1.0, 0.0, recipe.march_steps, recipe.march_distance, periodic: periodic, start_bias: start_bias)
              tau_zp = march_optical_depth(grid, sw, sh, sd, u, v, w, 0.0, 0.0, 1.0, recipe.march_steps, recipe.march_distance, periodic: periodic, start_bias: start_bias)

              tau_xn = march_optical_depth(grid, sw, sh, sd, u, v, w, -1.0, 0.0, 0.0, recipe.march_steps, recipe.march_distance, periodic: periodic, start_bias: start_bias)
              tau_yn = march_optical_depth(grid, sw, sh, sd, u, v, w, 0.0, -1.0, 0.0, recipe.march_steps, recipe.march_distance, periodic: periodic, start_bias: start_bias)
              tau_zn = march_optical_depth(grid, sw, sh, sd, u, v, w, 0.0, 0.0, -1.0, recipe.march_steps, recipe.march_distance, periodic: periodic, start_bias: start_bias)

              txp = ::Math.exp(-recipe.sigma_t * tau_xp)
              typ = ::Math.exp(-recipe.sigma_t * tau_yp)
              tzp = ::Math.exp(-recipe.sigma_t * tau_zp)
              txn = ::Math.exp(-recipe.sigma_t * tau_xn)
              tyn = ::Math.exp(-recipe.sigma_t * tau_yn)
              tzn = ::Math.exp(-recipe.sigma_t * tau_zn)

              ao_sum = 0.0
              ao_dirs.each do |dx, dy, dz|
                ao_sum += march_transmittance(grid, sw, sh, sd, u, v, w, dx, dy, dz, recipe.ao_steps, recipe.ao_distance, recipe.sigma_t, periodic: periodic, start_bias: start_bias)
              end
              ao = NoiseMath.clamp01(ao_sum * inv_ao_n)

              ms_sum = ::Math.exp(-ms_sigma * tau_xp) +
                       ::Math.exp(-ms_sigma * tau_yp) +
                       ::Math.exp(-ms_sigma * tau_zp) +
                       ::Math.exp(-ms_sigma * tau_xn) +
                       ::Math.exp(-ms_sigma * tau_yn) +
                       ::Math.exp(-ms_sigma * tau_zn)
              multiscatter = NoiseMath.clamp01(ms_sum / 6.0)

              idx = (sheet_row + base_x + out_x) * 4
              pix_pos[idx] = txp.clamp(0.0, 1.0).to_f32
              pix_pos[idx + 1] = typ.clamp(0.0, 1.0).to_f32
              pix_pos[idx + 2] = tzp.clamp(0.0, 1.0).to_f32
              pix_pos[idx + 3] = ao.to_f32

              pix_neg[idx] = txn.clamp(0.0, 1.0).to_f32
              pix_neg[idx + 1] = tyn.clamp(0.0, 1.0).to_f32
              pix_neg[idx + 2] = tzn.clamp(0.0, 1.0).to_f32
              pix_neg[idx + 3] = multiscatter.to_f32
            end
          end
        end

        [img_pos, img_neg]
      end

      private def self.render_bent_ao(
        recipe : Recipe,
        grid : Slice(Float32),
        ao_dirs : Array({Float64, Float64, Float64}),
        jobs : Int32,
      ) : Array(Luster::Image)
        sw = recipe.source_width
        sh = recipe.source_height
        sd = recipe.source_depth
        ow = recipe.output_width
        oh = recipe.output_height
        od = recipe.output_depth
        cols, _rows = recipe.resolved_output_layout
        sheet_w = recipe.output_sheet_width
        sheet_h = recipe.output_sheet_height

        img = Luster::Image.new(sheet_w, sheet_h, Luster::ColorSpace::Linear)
        pix = img.pixels

        inv_ow = 1.0 / ow.to_f64
        inv_oh = 1.0 / oh.to_f64
        inv_od = 1.0 / od.to_f64
        inv_ao_n = 1.0 / ao_dirs.size.to_f64
        periodic = recipe.wrap_mode == "periodic"
        start_bias = recipe.source_mesh ? (recipe.ray_bias_voxels / Math.min(sw, Math.min(sh, sd)).to_f64) : 0.0

        Parallel.each_index(od, jobs: jobs) do |out_z|
          w = (out_z.to_f64 + 0.5) * inv_od
          tile_x = out_z % cols
          tile_y = out_z // cols
          base_x = tile_x * ow
          base_y = tile_y * oh

          oh.times do |out_y|
            v = (out_y.to_f64 + 0.5) * inv_oh
            sheet_row = (base_y + out_y) * sheet_w
            ow.times do |out_x|
              u = (out_x.to_f64 + 0.5) * inv_ow

              ao_sum = 0.0
              bx = 0.0
              by = 0.0
              bz = 0.0
              ao_dirs.each do |dx, dy, dz|
                t = march_transmittance(grid, sw, sh, sd, u, v, w, dx, dy, dz, recipe.ao_steps, recipe.ao_distance, recipe.sigma_t, periodic: periodic, start_bias: start_bias)
                ao_sum += t
                bx += dx * t
                by += dy * t
                bz += dz * t
              end

              blen = ::Math.sqrt(bx * bx + by * by + bz * bz)
              if blen > 1e-6
                bx /= blen
                by /= blen
                bz /= blen
              else
                bx = 0.0
                by = 1.0
                bz = 0.0
              end
              ao = NoiseMath.clamp01(ao_sum * inv_ao_n)

              idx = (sheet_row + base_x + out_x) * 4
              pix[idx] = NoiseMath.clamp01(bx * 0.5 + 0.5).to_f32
              pix[idx + 1] = NoiseMath.clamp01(by * 0.5 + 0.5).to_f32
              pix[idx + 2] = NoiseMath.clamp01(bz * 0.5 + 0.5).to_f32
              pix[idx + 3] = ao.to_f32
            end
          end
        end

        [img]
      end

      private def self.render_scatter_lut(recipe : Recipe) : Luster::Image
        w, h = recipe.scatter_lut_size
        img = Luster::Image.new(w, h, Luster::ColorSpace::Linear)
        pix = img.pixels

        h.times do |y|
          v = (y.to_f64 + 0.5) / h.to_f64
          tau = v * SCATTER_TAU_MAX
          powder = NoiseMath.clamp01((1.0 - ::Math.exp(-2.0 * tau)) * ::Math.exp(-tau) * POWDER_SCALE)
          ms_energy = NoiseMath.clamp01(
            0.55 * ::Math.exp(-0.45 * tau) +
            0.30 * ::Math.exp(-0.18 * tau) +
            0.15 * ::Math.exp(-0.07 * tau)
          )
          row_base = y * w * 4

          w.times do |x|
            u = (x.to_f64 + 0.5) / w.to_f64
            cos_theta = u * 2.0 - 1.0
            p_fwd = henyey_greenstein(cos_theta, recipe.hg_forward_g)
            p_back = henyey_greenstein(cos_theta, recipe.hg_back_g)
            dual_phase = NoiseMath.mix(p_back, p_fwd, recipe.hg_blend)

            idx = row_base + x * 4
            pix[idx] = NoiseMath.clamp01(dual_phase / PHASE_SCALE).to_f32
            pix[idx + 1] = powder.to_f32
            pix[idx + 2] = ms_energy.to_f32
            pix[idx + 3] = 1.0_f32
          end
        end

        img
      end

      private def self.henyey_greenstein(mu : Float64, g : Float64) : Float64
        g2 = g * g
        denom = Math.max(1.0 + g2 - 2.0 * g * mu, 1e-4)
        (1.0 - g2) / (FOUR_PI * denom ** 1.5)
      end

      private def self.write_volume_image(path : String, image : Luster::Image, format : Luster::Format) : Nil
        if format.ktx2?
          Luster.atomic_write(path) do |io|
            Luster.encode_gpu_container(
              [image],
              io,
              format: Luster::Format::KTX2,
              pixel_format: Luster::GPUPixelFormat::RGBA8Unorm,
              supercompression: Luster::Codec::KTX2::Supercompression::Zlib
            )
          end
        else
          Luster.write(path, image, format: format, bit_depth: 8, lossless: true, atomic: true)
        end
      end

      private def self.generate_gdshaderinc(
        recipe : Recipe,
        bounds_min : Array(Float64)? = nil,
        bounds_max : Array(Float64)? = nil,
      ) : String
        lw, lh = recipe.scatter_lut_size
        String.build do |io|
          io << "// Generated by prism #{Prism::VERSION} (#{recipe.name})\n"
          io << "// Offline 3D volumetric occlusion, directional transmittance & dual-lobe scattering helpers\n\n"
          io << "const float PRISM_VOL_PHASE_SCALE = #{PHASE_SCALE};\n"
          io << "const float PRISM_VOL_POWDER_SCALE = #{POWDER_SCALE};\n"
          io << "const float PRISM_VOL_SCATTER_TAU_MAX = #{SCATTER_TAU_MAX};\n\n"

          if (bmin = bounds_min) && (bmax = bounds_max)
            io << "const vec3 PRISM_VOL_BOUNDS_MIN = vec3(#{bmin[0].round(6)}, #{bmin[1].round(6)}, #{bmin[2].round(6)});\n"
            io << "const vec3 PRISM_VOL_BOUNDS_MAX = vec3(#{bmax[0].round(6)}, #{bmax[1].round(6)}, #{bmax[2].round(6)});\n\n"
            io << <<-GLSL
              vec3 prism_vol_world_to_uvw(vec3 local_pos) {
              \treturn clamp((local_pos - PRISM_VOL_BOUNDS_MIN) / max(PRISM_VOL_BOUNDS_MAX - PRISM_VOL_BOUNDS_MIN, vec3(1e-5)), vec3(0.0), vec3(1.0));
              }

              GLSL
          end

          if recipe.mode == "six_axis"
            io << <<-GLSL
              // Returns vec4(directional_transmittance, isotropic_ao, multiscatter_ao, 1.0)
              vec4 prism_vol_sample_six_axis(
              \tsampler3D occ_pos_tex,
              \tsampler3D occ_neg_tex,
              \tvec3 uvw,
              \tvec3 dir_to_light
              ) {
              \tvec4 pos_s = texture(occ_pos_tex, uvw);
              \tvec4 neg_s = texture(occ_neg_tex, uvw);
              \tvec3 d2 = dir_to_light * dir_to_light;
              \tvec3 axis_t = vec3(
              \t\tdir_to_light.x >= 0.0 ? pos_s.r : neg_s.r,
              \t\tdir_to_light.y >= 0.0 ? pos_s.g : neg_s.g,
              \t\tdir_to_light.z >= 0.0 ? pos_s.b : neg_s.b
              \t);
              \tfloat sum_d2 = max(d2.x + d2.y + d2.z, 1e-5);
              \tfloat dir_trans = clamp(dot(axis_t, d2) / sum_d2, 0.0, 1.0);
              \treturn vec4(dir_trans, pos_s.a, neg_s.a, 1.0);
              }
              GLSL
          else
            io << <<-GLSL
              // Returns vec4(dir_trans_approx, isotropic_ao, bent_alignment, 1.0)
              vec4 prism_vol_sample_bent_ao(
              \tsampler3D bent_ao_tex,
              \tvec3 uvw,
              \tvec3 dir_to_light
              ) {
              \tvec4 s = texture(bent_ao_tex, uvw);
              \tvec3 bent_dir = normalize(s.rgb * 2.0 - 1.0 + vec3(0.0, 1e-5, 0.0));
              \tfloat align = clamp(dot(bent_dir, dir_to_light) * 0.5 + 0.5, 0.0, 1.0);
              \tfloat trans = mix(s.a * 0.45, clamp(s.a + 0.25 * align, 0.0, 1.0), align);
              \treturn vec4(trans, s.a, align, 1.0);
              }
              GLSL
          end

          if recipe.emit_scatter_lut?
            io << '\n'
            io << <<-GLSL
              // Returns vec3(dual_lobe_hg_phase, beer_powder, multiscatter_energy)
              vec3 prism_vol_sample_scatter_lut(
              \tsampler2D scatter_lut,
              \tfloat cos_theta,
              \tfloat optical_depth
              ) {
              \tfloat u = clamp(cos_theta * 0.5 + 0.5, 0.0, 1.0);
              \tfloat v = clamp(optical_depth / PRISM_VOL_SCATTER_TAU_MAX, 0.0, 1.0);
              \tvec2 lut_sz = vec2(#{lw.to_f64}, #{lh.to_f64});
              \tvec2 uv = vec2(
              \t\t0.5 / lut_sz.x + u * (1.0 - 1.0 / lut_sz.x),
              \t\t0.5 / lut_sz.y + v * (1.0 - 1.0 / lut_sz.y)
              \t);
              \tvec3 raw = textureLod(scatter_lut, uv, 0.0).rgb;
              \treturn vec3(raw.r * PRISM_VOL_PHASE_SCALE, raw.g / PRISM_VOL_POWDER_SCALE, raw.b);
              }
              GLSL
          end
        end
      end
    end
  end
end
