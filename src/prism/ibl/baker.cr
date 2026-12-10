require "json"
require "luster"
require "../math/noise"
require "../parallel"
require "../bake/godot_import"
require "./recipe"

module Prism
  module IBL
    struct IblResult
      include JSON::Serializable

      getter name : String
      getter irradiance_path : String
      getter radiance_path : String
      getter brdf_lut_path : String?
      getter include_path : String?
      getter import_paths : Array(String)
      getter sh_coeffs : Array(Array(Float64))
      getter irradiance_dimensions : Array(Int32)
      getter radiance_dimensions : Array(Int32)
      getter format : String
      getter total_disk_bytes : Int64
      getter total_vram_bytes : Int64
      getter elapsed_ms : Float64

      def initialize(
        @name : String,
        @irradiance_path : String,
        @radiance_path : String,
        @brdf_lut_path : String?,
        @include_path : String?,
        @import_paths : Array(String),
        @sh_coeffs : Array(Array(Float64)),
        @irradiance_dimensions : Array(Int32),
        @radiance_dimensions : Array(Int32),
        @format : String,
        @total_disk_bytes : Int64,
        @total_vram_bytes : Int64,
        @elapsed_ms : Float64,
      )
      end
    end

    module Baker
      FOUR_PI             = ::Math::PI * 4.0
      TWO_PI              = ::Math::PI * 2.0
      RADIANCE_MIP_LEVELS = 5

      def self.render_source_sky(recipe : Recipe, source_root : String? = nil, jobs : Int32 = Parallel.default_jobs) : Luster::Image
        if src = recipe.source_sky
          resolved = resolve_source_path(src, source_root)
          raise ValidationError.new("IBL source_sky file not found: '#{resolved}'") unless File.file?(resolved)
          return Luster.read(resolved, color_space: Luster::ColorSpace::Linear)
        end

        render_procedural_space_sky(recipe, jobs)
      end

      def self.project_irradiance_sh(equirect : Luster::Image) : Array({Float64, Float64, Float64})
        w = equirect.width
        h = equirect.height
        inv_w = 1.0 / w.to_f64
        inv_h = 1.0 / h.to_f64

        c0 = 0.28209479177387814
        c1 = 0.4886025119029199
        c2 = 1.0925484305920792
        c3 = 0.31539156525252005
        c4 = 0.5462742152960396

        # Irradiance L2 band weights normalized by pi so uniform sky = 1.0
        b0 = 1.0 * c0 * c0
        b1 = (2.0 / 3.0) * c1 * c1
        b2 = 0.25 * c2 * c2
        b3 = 0.25 * c3 * c3
        b4 = 0.25 * c4 * c4
        weights = {b0, b1, b1, b1, b2, b2, b3, b2, b4}

        acc_r = StaticArray(Float64, 9).new(0.0)
        acc_g = StaticArray(Float64, 9).new(0.0)
        acc_b = StaticArray(Float64, 9).new(0.0)
        omega_sum = 0.0

        dtheta = ::Math::PI * inv_h
        dphi = TWO_PI * inv_w

        h.times do |row|
          theta = (row.to_f64 + 0.5) * inv_h * ::Math::PI
          sin_t = ::Math.sin(theta)
          dy = ::Math.cos(theta)
          d_omega = sin_t * dtheta * dphi

          w.times do |col|
            u = (col.to_f64 + 0.5) * inv_w
            phi = (u - 0.5) * TWO_PI
            dx = sin_t * ::Math.cos(phi)
            dz = sin_t * ::Math.sin(phi)

            px = equirect.pixel(col, row)
            lr = px[0].to_f64
            lg = px[1].to_f64
            lb = px[2].to_f64

            basis = sh_raw_basis(dx, dy, dz)
            9.times do |idx|
              bw = basis[idx] * d_omega
              acc_r[idx] += lr * bw
              acc_g[idx] += lg * bw
              acc_b[idx] += lb * bw
            end
            omega_sum += d_omega
          end
        end

        norm = omega_sum > 1e-8 ? (FOUR_PI / omega_sum) : 1.0
        Array({Float64, Float64, Float64}).new(9) do |idx|
          scale = weights[idx] * norm
          {acc_r[idx] * scale, acc_g[idx] * scale, acc_b[idx] * scale}
        end
      end

      def self.render_irradiance_map(
        sh : Array({Float64, Float64, Float64}),
        width : Int32,
        height : Int32,
      ) : Luster::Image
        img = Luster::Image.new(width, height, Luster::ColorSpace::Linear)
        pix = img.pixels
        inv_w = 1.0 / width.to_f64
        inv_h = 1.0 / height.to_f64

        height.times do |row|
          theta = (row.to_f64 + 0.5) * inv_h * ::Math::PI
          sin_t = ::Math.sin(theta)
          dy = ::Math.cos(theta)
          row_base = row * width * 4

          width.times do |col|
            u = (col.to_f64 + 0.5) * inv_w
            phi = (u - 0.5) * TWO_PI
            dx = sin_t * ::Math.cos(phi)
            dz = sin_t * ::Math.sin(phi)

            er, eg, eb = eval_irradiance_sh(sh, dx, dy, dz)
            idx = row_base + col * 4
            pix[idx] = er.to_f32
            pix[idx + 1] = eg.to_f32
            pix[idx + 2] = eb.to_f32
            pix[idx + 3] = 1.0_f32
          end
        end

        img
      end

      def self.render_radiance_equirect(
        source : Luster::Image,
        width : Int32,
        height : Int32,
        roughness : Float64,
        samples : Int32,
        jobs : Int32 = Parallel.default_jobs,
      ) : Luster::Image
        img = Luster::Image.new(width, height, Luster::ColorSpace::Linear)
        pix = img.pixels
        inv_w = 1.0 / width.to_f64
        inv_h = 1.0 / height.to_f64
        alpha = Math.max(0.02, roughness * roughness)

        Parallel.each_index(height, jobs: jobs) do |row|
          theta = (row.to_f64 + 0.5) * inv_h * ::Math::PI
          sin_t = ::Math.sin(theta)
          ny = ::Math.cos(theta)
          row_base = row * width * 4

          width.times do |col|
            u = (col.to_f64 + 0.5) * inv_w
            phi = (u - 0.5) * TWO_PI
            nx = sin_t * ::Math.cos(phi)
            nz = sin_t * ::Math.sin(phi)

            pr, pg, pb = convolve_ggx_pixel(source, nx, ny, nz, alpha, samples)
            idx = row_base + col * 4
            pix[idx] = pr.to_f32
            pix[idx + 1] = pg.to_f32
            pix[idx + 2] = pb.to_f32
            pix[idx + 3] = 1.0_f32
          end
        end

        img
      end

      def self.render_brdf_lut(size : Int32, samples : Int32, jobs : Int32 = Parallel.default_jobs) : Luster::Image
        img = Luster::Image.new(size, size, Luster::ColorSpace::Linear)
        pix = img.pixels
        inv_sz = 1.0 / size.to_f64

        Parallel.each_index(size, jobs: jobs) do |row|
          rough = ((row.to_f64 + 0.5) * inv_sz).clamp(0.02, 1.0)
          alpha = rough * rough
          k = (rough * rough) * 0.5
          row_base = row * size * 4

          size.times do |col|
            ndotv = Math.max((col.to_f64 + 0.5) * inv_sz, 1e-4)
            vx = ::Math.sqrt(Math.max(1.0 - ndotv * ndotv, 0.0))
            vz = ndotv

            scale, bias = integrate_brdf_texel(vx, vz, alpha, k, ndotv, samples)
            idx = row_base + col * 4
            pix[idx] = scale.to_f32
            pix[idx + 1] = bias.to_f32
            pix[idx + 2] = 0.0_f32
            pix[idx + 3] = 1.0_f32
          end
        end

        img
      end

      def self.bake(
        recipe : Recipe,
        output_dir : String,
        include_dir : String? = nil,
        jobs : Int32 = Parallel.default_jobs,
        res_root : String? = nil,
        source_root : String? = nil,
      ) : IblResult
        started = Time.instant
        source_img = render_source_sky(recipe, source_root: source_root, jobs: jobs)
        sh = project_irradiance_sh(source_img)
        irr_img = render_irradiance_map(sh, recipe.irradiance_width, recipe.irradiance_height)

        irr_path = File.expand_path(recipe.irradiance_filename, output_dir)
        rad_path = File.expand_path(recipe.radiance_filename, output_dir)

        write_hdr_image(irr_path, [irr_img], recipe.format)

        rad_mips = build_radiance_mips(recipe, source_img, jobs)
        write_hdr_image(rad_path, rad_mips, recipe.format)

        import_paths = [] of String
        if recipe.emit_godot_import?
          import_paths << Bake::GodotImport.write_hdr_ibl_import(irr_path, mipmaps: false, res_root: res_root)
          import_paths << Bake::GodotImport.write_hdr_ibl_import(rad_path, mipmaps: true, res_root: res_root)
        end

        brdf_path : String? = nil
        brdf_vram = 0_i64
        total_disk = File.size(irr_path).to_i64 + File.size(rad_path).to_i64

        if recipe.emit_brdf_lut?
          brdf_img = render_brdf_lut(recipe.brdf_size, recipe.brdf_samples, jobs)
          bpath = File.expand_path(recipe.brdf_lut_filename, output_dir)
          Luster.write(bpath, brdf_img, format: Luster::Format::PNG, bit_depth: 16, lossless: true, atomic: true)
          brdf_path = bpath
          total_disk += File.size(bpath).to_i64
          brdf_vram = recipe.brdf_size.to_i64 * recipe.brdf_size.to_i64 * 8_i64
          if recipe.emit_godot_import?
            import_paths << Bake::GodotImport.write_2d_texture_import(
              bpath,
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
          ipath = File.expand_path(recipe.include_filename, target_inc)
          Luster.atomic_write(ipath) { |io| io.print(generate_gdshaderinc(recipe, sh)) }
          inc_path = ipath
        end

        irr_vram = recipe.irradiance_width.to_i64 * recipe.irradiance_height.to_i64 * 8_i64
        rad_vram = (recipe.radiance_width.to_i64 * recipe.radiance_height.to_i64 * 8_i64 * 4_i64) // 3_i64
        elapsed_ms = (Time.instant - started).total_milliseconds.round(2)

        IblResult.new(
          name: recipe.name,
          irradiance_path: irr_path,
          radiance_path: rad_path,
          brdf_lut_path: brdf_path,
          include_path: inc_path,
          import_paths: import_paths,
          sh_coeffs: sh.map { |coeff| [coeff[0].round(6), coeff[1].round(6), coeff[2].round(6)] },
          irradiance_dimensions: [recipe.irradiance_width, recipe.irradiance_height],
          radiance_dimensions: [recipe.radiance_width, recipe.radiance_height],
          format: recipe.format.label,
          total_disk_bytes: total_disk,
          total_vram_bytes: irr_vram + rad_vram + brdf_vram,
          elapsed_ms: elapsed_ms
        )
      end

      def self.generate_gdshaderinc(recipe : Recipe, sh : Array({Float64, Float64, Float64})) : String
        vecs = sh.map { |coeff| "vec3(#{coeff[0].round(6)}, #{coeff[1].round(6)}, #{coeff[2].round(6)})" }.join(",\n\t")
        <<-GD
          // Generated by prism #{Prism::VERSION} (#{recipe.name})
          // Offline L2 SH sky irradiance, GGX equirect radiance, and split-sum BRDF helpers

          const vec3 PRISM_IBL_SH[9] = {
          \t#{vecs}
          };

          vec2 prism_ibl_dir_to_equirect_uv(vec3 d) {
          \tvec3 n = normalize(d);
          \tfloat u = atan(n.z, n.x) / 6.28318530718 + 0.5;
          \tfloat v = acos(clamp(n.y, -1.0, 1.0)) / 3.14159265359;
          \treturn vec2(u, v);
          }

          vec3 prism_ibl_eval_irradiance_sh(vec3 n) {
          \tvec3 d = normalize(n);
          \tvec3 col = PRISM_IBL_SH[0]
          \t\t+ PRISM_IBL_SH[1] * d.y
          \t\t+ PRISM_IBL_SH[2] * d.z
          \t\t+ PRISM_IBL_SH[3] * d.x
          \t\t+ PRISM_IBL_SH[4] * (d.x * d.y)
          \t\t+ PRISM_IBL_SH[5] * (d.y * d.z)
          \t\t+ PRISM_IBL_SH[6] * (3.0 * d.z * d.z - 1.0)
          \t\t+ PRISM_IBL_SH[7] * (d.x * d.z)
          \t\t+ PRISM_IBL_SH[8] * (d.x * d.x - d.y * d.y);
          \treturn max(col, vec3(0.0));
          }

          vec3 prism_ibl_sample_irradiance(sampler2D irr_tex, vec3 n) {
          \treturn textureLod(irr_tex, prism_ibl_dir_to_equirect_uv(n), 0.0).rgb;
          }

          vec3 prism_ibl_sample_radiance(sampler2D rad_tex, vec3 refl_dir, float roughness, float max_lod) {
          \treturn textureLod(rad_tex, prism_ibl_dir_to_equirect_uv(refl_dir), clamp(roughness, 0.0, 1.0) * max_lod).rgb;
          }

          vec2 prism_ibl_sample_brdf(sampler2D brdf_lut, float ndotv, float roughness) {
          \treturn textureLod(brdf_lut, vec2(clamp(ndotv, 0.0, 1.0), clamp(roughness, 0.0, 1.0)), 0.0).rg;
          }
          GD
      end

      private def self.build_radiance_mips(recipe : Recipe, source : Luster::Image, jobs : Int32) : Array(Luster::Image)
        if recipe.format.hdr?
          return [
            render_radiance_equirect(
              source,
              recipe.radiance_width,
              recipe.radiance_height,
              recipe.radiance_roughness,
              recipe.radiance_samples,
              jobs
            ),
          ]
        end

        w = recipe.radiance_width
        h = recipe.radiance_height
        Array(Luster::Image).new(RADIANCE_MIP_LEVELS) do |lvl|
          rough = Math.max(0.04, lvl.to_f64 / (RADIANCE_MIP_LEVELS - 1).to_f64)
          samples = Math.max(16, recipe.radiance_samples // (lvl == 0 ? 1 : 2))
          mip_img = render_radiance_equirect(source, w, h, rough, samples, jobs)
          w = Math.max(1, w // 2)
          h = Math.max(1, h // 2)
          mip_img
        end
      end

      private def self.render_procedural_space_sky(recipe : Recipe, jobs : Int32) : Luster::Image
        w = recipe.source_width
        h = recipe.source_height
        img = Luster::Image.new(w, h, Luster::ColorSpace::Linear)
        pix = img.pixels
        inv_w = 1.0 / w.to_f64
        inv_h = 1.0 / h.to_f64

        sx, sy, sz = normalize3(recipe.star_dir[0], recipe.star_dir[1], recipe.star_dir[2])
        pr = recipe.nebula_primary
        sr = recipe.nebula_secondary
        pb = recipe.planet_bounce_color
        sc = recipe.star_color
        seed_off = recipe.sky_seed * 0.073

        Parallel.each_index(h, jobs: jobs) do |row|
          theta = (row.to_f64 + 0.5) * inv_h * ::Math::PI
          sin_t = ::Math.sin(theta)
          dy = ::Math.cos(theta)
          row_base = row * w * 4

          w.times do |col|
            u = (col.to_f64 + 0.5) * inv_w
            phi = (u - 0.5) * TWO_PI
            dx = sin_t * ::Math.cos(phi)
            dz = sin_t * ::Math.sin(phi)

            gal_lat = dy * 0.72 + dx * 0.42 - dz * 0.24
            nu = NoiseMath.fract(dx * 0.45 + seed_off)
            nv = NoiseMath.fract(dy * 0.45 + seed_off * 1.7)
            nw = NoiseMath.fract(dz * 0.45 + seed_off * 2.3)
            warp = NoiseMath.periodic_fbm3(nu, nv, nw, 4, 3)
            band = ::Math.exp(-(gal_lat + (warp - 0.5) * 0.36).abs * 3.2)
            dust = NoiseMath.smoothstep(0.44, 0.78, warp) * ::Math.exp(-gal_lat.abs * 9.0) * recipe.dust_lane_strength
            ridge = NoiseMath.smoothstep(0.38, 0.86, NoiseMath.periodic_fbm3(NoiseMath.fract(nu + warp * 0.2), nv, nw, 6, 3))
            neb_scale = (1.0 - dust * 0.72) * recipe.nebula_intensity

            nr = (pr[0] * (band * 0.58 + ridge * 0.55) + sr[0] * ridge * 0.65) * neb_scale
            ng = (pr[1] * (band * 0.58 + ridge * 0.55) + sr[1] * ridge * 0.65) * neb_scale
            nb = (pr[2] * (band * 0.58 + ridge * 0.55) + sr[2] * ridge * 0.65) * neb_scale

            sun_dot = Math.max(0.0, dx * sx + dy * sy + dz * sz)
            sun_glow = (sun_dot ** 24.0) * 1.2 + (sun_dot ** 4.0) * 0.14
            b_weight = (dy < 0.0 ? (-dy * 0.35) : 0.06) + band * 0.08

            idx = row_base + col * 4
            pix[idx] = (0.02 + nr + pb[0] * b_weight + sc[0] * sun_glow * recipe.star_energy).to_f32
            pix[idx + 1] = (0.028 + ng + pb[1] * b_weight + sc[1] * sun_glow * recipe.star_energy).to_f32
            pix[idx + 2] = (0.045 + nb + pb[2] * b_weight + sc[2] * sun_glow * recipe.star_energy).to_f32
            pix[idx + 3] = 1.0_f32
          end
        end

        img
      end

      private def self.convolve_ggx_pixel(
        source : Luster::Image,
        nx : Float64,
        ny : Float64,
        nz : Float64,
        alpha : Float64,
        samples : Int32,
      ) : {Float64, Float64, Float64}
        tx, ty, tz, bx, by, bz = tangent_frame(nx, ny, nz)
        a2 = alpha * alpha
        inv_samples = 1.0 / samples.to_f64

        acc_r = 0.0
        acc_g = 0.0
        acc_b = 0.0
        total_w = 0.0

        samples.times do |idx|
          xi1 = idx.to_f64 * inv_samples
          xi2 = radical_inverse_vdc(idx.to_u32)

          hx, hy, hz = ggx_half_vector(xi1, xi2, a2, tx, ty, tz, bx, by, bz, nx, ny, nz)
          hdotv = Math.max(hx * nx + hy * ny + hz * nz, 0.0)
          lx = 2.0 * hdotv * hx - nx
          ly = 2.0 * hdotv * hy - ny
          lz = 2.0 * hdotv * hz - nz

          ndotl = Math.max(nx * lx + ny * ly + nz * lz, 0.0)
          if ndotl > 0.0
            sr, sg, sb = sample_equirect_dir(source, lx, ly, lz)
            acc_r += sr * ndotl
            acc_g += sg * ndotl
            acc_b += sb * ndotl
            total_w += ndotl
          end
        end

        return {0.0, 0.0, 0.0} if total_w <= 1e-8
        inv_w = 1.0 / total_w
        {acc_r * inv_w, acc_g * inv_w, acc_b * inv_w}
      end

      private def self.integrate_brdf_texel(
        vx : Float64,
        vz : Float64,
        alpha : Float64,
        k : Float64,
        ndotv : Float64,
        samples : Int32,
      ) : {Float64, Float64}
        a2 = alpha * alpha
        inv_samples = 1.0 / samples.to_f64
        scale_acc = 0.0
        bias_acc = 0.0

        samples.times do |idx|
          xi1 = idx.to_f64 * inv_samples
          xi2 = radical_inverse_vdc(idx.to_u32)

          phi = TWO_PI * xi1
          cos_theta = ::Math.sqrt((1.0 - xi2) / Math.max(1.0 + (a2 - 1.0) * xi2, 1e-6))
          sin_theta = ::Math.sqrt(Math.max(1.0 - cos_theta * cos_theta, 0.0))

          hx = ::Math.cos(phi) * sin_theta
          hz = cos_theta

          vdoth = Math.max(vx * hx + vz * hz, 0.0)
          lz = 2.0 * vdoth * hz - vz

          ndotl = Math.max(lz, 0.0)
          ndoth = Math.max(hz, 0.0)

          if ndotl > 0.0
            g_vis = (geometry_smith_ibl(ndotv, ndotl, k) * vdoth) / Math.max(ndoth * ndotv, 1e-5)
            fc = (1.0 - vdoth) ** 5.0
            scale_acc += (1.0 - fc) * g_vis
            bias_acc += fc * g_vis
          end
        end

        {(scale_acc * inv_samples).clamp(0.0, 1.0), (bias_acc * inv_samples).clamp(0.0, 1.0)}
      end

      private def self.geometry_smith_ibl(ndotv : Float64, ndotl : Float64, k : Float64) : Float64
        gv = ndotv / (ndotv * (1.0 - k) + k)
        gl = ndotl / (ndotl * (1.0 - k) + k)
        gv * gl
      end

      private def self.ggx_half_vector(
        xi1 : Float64,
        xi2 : Float64,
        a2 : Float64,
        tx : Float64,
        ty : Float64,
        tz : Float64,
        bx : Float64,
        by : Float64,
        bz : Float64,
        nx : Float64,
        ny : Float64,
        nz : Float64,
      ) : {Float64, Float64, Float64}
        phi = TWO_PI * xi1
        cos_theta = ::Math.sqrt((1.0 - xi2) / Math.max(1.0 + (a2 - 1.0) * xi2, 1e-6))
        sin_theta = ::Math.sqrt(Math.max(1.0 - cos_theta * cos_theta, 0.0))
        lx = ::Math.cos(phi) * sin_theta
        ly = ::Math.sin(phi) * sin_theta
        lz = cos_theta
        normalize3(
          tx * lx + bx * ly + nx * lz,
          ty * lx + by * ly + ny * lz,
          tz * lx + bz * ly + nz * lz
        )
      end

      private def self.tangent_frame(nx : Float64, ny : Float64, nz : Float64) : {Float64, Float64, Float64, Float64, Float64, Float64}
        ux, uy, uz = ny.abs < 0.999 ? {0.0, 1.0, 0.0} : {1.0, 0.0, 0.0}
        tx, ty, tz = normalize3(uy * nz - uz * ny, uz * nx - ux * nz, ux * ny - uy * nx)
        bx = ny * tz - nz * ty
        by = nz * tx - nx * tz
        bz = nx * ty - ny * tx
        {tx, ty, tz, bx, by, bz}
      end

      private def self.radical_inverse_vdc(bits : UInt32) : Float64
        b = ((bits & 0xFFFF0000_u32) >> 16) | ((bits & 0x0000FFFF_u32) << 16)
        b = ((b & 0xFF00FF00_u32) >> 8) | ((b & 0x00FF00FF_u32) << 8)
        b = ((b & 0xF0F0F0F0_u32) >> 4) | ((b & 0x0F0F0F0F_u32) << 4)
        b = ((b & 0xCCCCCCCC_u32) >> 2) | ((b & 0x33333333_u32) << 2)
        b = ((b & 0xAAAAAAAA_u32) >> 1) | ((b & 0x55555555_u32) << 1)
        b.to_f64 * 2.3283064365386963e-10
      end

      private def self.sample_equirect_dir(img : Luster::Image, dx : Float64, dy : Float64, dz : Float64) : {Float64, Float64, Float64}
        u = ::Math.atan2(dz, dx) / TWO_PI + 0.5
        v = ::Math.acos(dy.clamp(-1.0, 1.0)) / ::Math::PI
        w = img.width
        h = img.height
        fx = NoiseMath.fract(u) * w.to_f64 - 0.5
        fy = (v.clamp(0.0, 1.0) * h.to_f64 - 0.5).clamp(0.0, (h - 1).to_f64)

        x0 = fx.floor.to_i32 % w
        x0 += w if x0 < 0
        x1 = (x0 + 1) % w
        y0 = fy.floor.to_i32.clamp(0, h - 1)
        y1 = Math.min(y0 + 1, h - 1)
        tx = fx - fx.floor
        ty = fy - fy.floor

        c00 = img.pixel(x0, y0)
        c10 = img.pixel(x1, y0)
        c01 = img.pixel(x0, y1)
        c11 = img.pixel(x1, y1)

        {
          mix2(c00[0].to_f64, c10[0].to_f64, c01[0].to_f64, c11[0].to_f64, tx, ty),
          mix2(c00[1].to_f64, c10[1].to_f64, c01[1].to_f64, c11[1].to_f64, tx, ty),
          mix2(c00[2].to_f64, c10[2].to_f64, c01[2].to_f64, c11[2].to_f64, tx, ty),
        }
      end

      private def self.mix2(c00 : Float64, c10 : Float64, c01 : Float64, c11 : Float64, tx : Float64, ty : Float64) : Float64
        m0 = c00 + (c10 - c00) * tx
        m1 = c01 + (c11 - c01) * tx
        m0 + (m1 - m0) * ty
      end

      private def self.normalize3(x : Float64, y : Float64, z : Float64) : {Float64, Float64, Float64}
        len = ::Math.sqrt(x * x + y * y + z * z)
        return {0.0, 1.0, 0.0} if len <= 1e-9
        inv = 1.0 / len
        {x * inv, y * inv, z * inv}
      end

      private def self.sh_raw_basis(dx : Float64, dy : Float64, dz : Float64) : StaticArray(Float64, 9)
        b = StaticArray(Float64, 9).new(0.0)
        b[0] = 1.0
        b[1] = dy
        b[2] = dz
        b[3] = dx
        b[4] = dx * dy
        b[5] = dy * dz
        b[6] = 3.0 * dz * dz - 1.0
        b[7] = dx * dz
        b[8] = dx * dx - dy * dy
        b
      end

      private def self.eval_irradiance_sh(sh : Array({Float64, Float64, Float64}), dx : Float64, dy : Float64, dz : Float64) : {Float64, Float64, Float64}
        basis = sh_raw_basis(dx, dy, dz)
        rr = 0.0
        rg = 0.0
        rb = 0.0
        9.times do |idx|
          coeff = sh[idx]
          weight = basis[idx]
          rr += coeff[0] * weight
          rg += coeff[1] * weight
          rb += coeff[2] * weight
        end
        {Math.max(0.0, rr), Math.max(0.0, rg), Math.max(0.0, rb)}
      end

      private def self.resolve_source_path(src : String, source_root : String?) : String
        return src if Path[src].absolute?
        if root = source_root
          cand = File.expand_path(src, root)
          return cand if File.file?(cand)
        end
        File.expand_path(src)
      end

      private def self.write_hdr_image(path : String, mips : Array(Luster::Image), format : Luster::Format) : Nil
        if format.ktx2?
          Luster.atomic_write(path) do |io|
            Luster.encode_gpu_container(
              mips,
              io,
              format: Luster::Format::KTX2,
              pixel_format: Luster::GPUPixelFormat::RGBA16F,
              supercompression: Luster::Codec::KTX2::Supercompression::Zlib
            )
          end
        else
          Luster.write(path, mips.first, format: Luster::Format::HDR, atomic: true)
        end
      end
    end
  end
end
