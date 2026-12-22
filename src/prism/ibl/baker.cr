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
      getter sky_cubemap_path : String?
      getter sky_face_size : Int32?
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
        @sky_cubemap_path : String? = nil,
        @sky_face_size : Int32? = nil,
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
        sh_r = StaticArray(Float64, 9).new { |i| sh[i][0] }
        sh_g = StaticArray(Float64, 9).new { |i| sh[i][1] }
        sh_b = StaticArray(Float64, 9).new { |i| sh[i][2] }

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

            er, eg, eb = Prism::SIMD.eval_sh9(sh_r.to_unsafe, sh_g.to_unsafe, sh_b.to_unsafe, dx, dy, dz)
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

      # Renders a 6-face HDR procedural space sky cubemap matching `sky_cubemap_bake.glsl`.
      # Preserves `dust_transmission` in the alpha channel (`[0.05, 1.0]`).
      def self.render_space_sky_cubemap(
        recipe : Recipe,
        jobs : Int32 = Parallel.default_jobs,
      ) : Luster::Cubemap
        face_size = recipe.sky_face_size
        faces = Array(Luster::Image).new(6) { Luster::Image.new(face_size, face_size, Luster::ColorSpace::Linear) }

        pr = recipe.nebula_primary
        sr = recipe.nebula_secondary
        neb_int = recipe.nebula_intensity
        dust_str = recipe.dust_lane_strength
        pb = recipe.planet_bounce_color
        seed = recipe.sky_seed
        star_scale = Math.max(recipe.star_density_scale, 0.0)
        seed_off_x = seed * 1.71
        seed_off_y = seed * 0.93
        seed_off_z = seed * 2.37
        px_rad = 1.6 / face_size.to_f64
        inv_face = 1.0 / face_size.to_f64

        Parallel.each_index(6 * face_size, jobs: jobs) do |global_row|
          face_idx = global_row // face_size
          py = global_row % face_size
          pix = faces[face_idx].pixels
          cv = (py.to_f64 + 0.5) * inv_face * 2.0 - 1.0
          row_base = py * face_size * 4

          face_size.times do |px|
            cu = (px.to_f64 + 0.5) * inv_face * 2.0 - 1.0
            dx, dy, dz = Luster::Transforms::Sky.face_uv_to_dir(face_idx, cu, cv)

            gal_lat = dy * 0.72 + dx * 0.42 - dz * 0.24
            npx = dx * 2.4 + seed_off_x
            npy = dy * 2.4 + seed_off_y
            npz = dz * 2.4 + seed_off_z

            wx = sky_gnoise3(npx * 1.35, npy * 1.35, npz * 1.35) * 0.72
            wy = sky_gnoise3(npx * 1.35 + 8.1, npy * 1.35 - 4.3, npz * 1.35 + 12.7) * 0.72
            wz = sky_gnoise3(npx * 1.35 - 5.9, npy * 1.35 + 9.7, npz * 1.35 + 3.4) * 0.72

            n1 = sky_fbm6(npx + wx, npy + wy, npz + wz)
            n2 = sky_fbm6(dx * 4.8 - wx * 1.1 + seed_off_x * 1.45, dy * 4.8 - wy * 1.1 + seed_off_y * 1.45, dz * 4.8 - wz * 1.1 + seed_off_z * 1.45)
            filaments = sky_ridged_fbm5(dx * 3.6 + wx * 1.35 + seed_off_x * 0.73, dy * 3.6 + wy * 1.35 + seed_off_y * 0.73, dz * 3.6 + wz * 1.35 + seed_off_z * 0.73)

            gal_band = ::Math.exp(-(gal_lat + (n1 - 0.5) * 0.34).abs * 3.2)
            milky_glow = ::Math.exp(-(gal_lat + wy * 0.18).abs * 6.5) * (0.45 + 0.55 * n1)

            dust_f = sky_fbm6(dx * 6.2 + wx * 1.45 + seed * 2.1, dy * 6.2 + wy * 1.45 + seed * 2.1, dz * 6.2 + wz * 1.45 + seed * 2.1)
            dark_lane = NoiseMath.smoothstep(0.40, 0.76, dust_f * 0.65 + (1.0 - filaments) * 0.35) *
                        ::Math.exp(-(gal_lat + (n1 - 0.5) * 0.14).abs * 9.5) *
                        dust_str

            cloud_curtain = NoiseMath.smoothstep(0.36, 0.80, n1 * 0.58 + n2 * 0.42)
            pillar_edge = NoiseMath.smoothstep(0.48, 0.88, filaments) * NoiseMath.smoothstep(0.28, 0.72, gal_band + n1 * 0.35)
            accent = NoiseMath.smoothstep(0.46, 0.84, n2 * 0.55 + filaments * 0.45) * NoiseMath.smoothstep(0.32, 0.78, n1)

            dl_neb = (1.0 - (dark_lane * 0.78).clamp(0.0, 0.88)) * neb_int
            prim_w = gal_band * 0.54 + cloud_curtain * 0.56 + pillar_edge * 0.42
            sec_w = accent * 0.72 + pillar_edge * 0.36
            neb_r = (pr[0] * prim_w + sr[0] * sec_w) * dl_neb
            neb_g = (pr[1] * prim_w + sr[1] * sec_w) * dl_neb
            neb_b = (pr[2] * prim_w + sr[2] * sec_w) * dl_neb

            mg_fade = milky_glow * 0.028 * (1.0 - (dark_lane * 0.70).clamp(0.0, 0.85))
            bg_r = 0.0022 + pb[0] * (gal_band * 0.012) + NoiseMath.mix(pr[0], 0.35, 0.5) * mg_fade
            bg_g = 0.0032 + pb[1] * (gal_band * 0.012) + NoiseMath.mix(pr[1], 0.44, 0.5) * mg_fade
            bg_b = 0.0070 + pb[2] * (gal_band * 0.012) + NoiseMath.mix(pr[2], 0.62, 0.5) * mg_fade

            dust_transmission = (1.0 - dark_lane * 0.72).clamp(0.05, 1.0)

            s_r = 0.0
            s_g = 0.0
            s_b = 0.0
            if star_scale > 0.0
              l1r, l1g, l1b = sky_star_layer_aa(dx, dy, dz, 380.0, 0.966, 0.38, px_rad)
              l2r, l2g, l2b = sky_star_layer_aa(dx, dy, dz, 235.0, 0.978, 0.82, px_rad)
              l3r, l3g, l3b = sky_star_layer_aa(dx, dy, dz, 150.0, 0.986, 1.45, px_rad)
              w1 = 0.30 + 0.70 * gal_band
              w2 = 0.55 + 0.45 * gal_band
              sf = dust_transmission * star_scale
              s_r = (l1r * w1 + l2r * w2 + l3r) * sf
              s_g = (l1g * w1 + l2g * w2 + l3g) * sf
              s_b = (l1b * w1 + l2b * w2 + l3b) * sf
            end

            idx = row_base + px * 4
            pix[idx] = Math.max(bg_r + neb_r + s_r, 0.0).to_f32
            pix[idx + 1] = Math.max(bg_g + neb_g + s_g, 0.0).to_f32
            pix[idx + 2] = Math.max(bg_b + neb_b + s_b, 0.0).to_f32
            pix[idx + 3] = dust_transmission.to_f32
          end
        end

        Luster::Cubemap.new(faces)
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
        sky_path : String? = nil
        sky_vram = 0_i64
        sky_disk = 0_i64
        sky_cube : Luster::Cubemap? = nil
        import_paths = [] of String

        source_img = if recipe.emit_sky_cubemap?
                       if recipe.source_sky
                         loaded = render_source_sky(recipe, source_root: source_root, jobs: jobs)
                         sky_cube = Luster::Transforms::Sky.equirect_to_cubemap(loaded, face_size: recipe.sky_face_size)
                         loaded
                       else
                         cube = render_space_sky_cubemap(recipe, jobs: jobs)
                         sky_cube = cube
                         Luster::Transforms::Sky.cubemap_to_equirect(cube, width: recipe.source_width, height: recipe.source_height)
                       end
                     else
                       render_source_sky(recipe, source_root: source_root, jobs: jobs)
                     end

        if cube = sky_cube
          levels = recipe.sky_mips? ? Luster::Transforms::Mips.generate_cubemap(cube) : [cube.faces]
          spath = File.expand_path(recipe.sky_filename, output_dir)
          write_sky_cubemap(spath, levels, recipe.sky_format, recipe.sky_ktx2_mode, recipe.ktx2_quality)
          sky_path = spath
          sky_disk = File.size(spath).to_i64
          sky_vram = estimate_sky_cubemap_vram(recipe, levels)
          if recipe.emit_godot_import?
            import_paths << Bake::GodotImport.write_hdr_ibl_import(spath, mipmaps: recipe.sky_mips?, res_root: res_root)
          end
        end

        sh = project_irradiance_sh(source_img)
        irr_img = render_irradiance_map(sh, recipe.irradiance_width, recipe.irradiance_height)

        irr_path = File.expand_path(recipe.irradiance_filename, output_dir)
        rad_path = File.expand_path(recipe.radiance_filename, output_dir)

        write_hdr_image(irr_path, [irr_img], recipe.format, recipe.ktx2_mode, recipe.ktx2_quality)

        rad_mips = build_radiance_mips(recipe, source_img, jobs)
        write_hdr_image(rad_path, rad_mips, recipe.format, recipe.ktx2_mode, recipe.ktx2_quality)

        if recipe.emit_godot_import?
          import_paths << Bake::GodotImport.write_hdr_ibl_import(irr_path, mipmaps: false, res_root: res_root)
          import_paths << Bake::GodotImport.write_hdr_ibl_import(rad_path, mipmaps: true, res_root: res_root)
        end

        brdf_path : String? = nil
        brdf_vram = 0_i64
        total_disk = File.size(irr_path).to_i64 + File.size(rad_path).to_i64 + sky_disk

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

        irr_vram, rad_vram = estimate_hdr_vram(recipe, rad_mips)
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
          total_vram_bytes: irr_vram + rad_vram + brdf_vram + sky_vram,
          elapsed_ms: elapsed_ms,
          sky_cubemap_path: sky_path,
          sky_face_size: sky_path ? recipe.sky_face_size : nil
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
        Prism::SIMD.integrate_brdf_texel(vx, vz, alpha, k, ndotv, samples)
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

      private def self.resolve_source_path(src : String, source_root : String?) : String
        return src if Path[src].absolute?
        if root = source_root
          cand = File.expand_path(src, root)
          return cand if File.file?(cand)
        end
        File.expand_path(src)
      end

      private def self.estimate_hdr_vram(recipe : Recipe, rad_mips : Array(Luster::Image)) : {Int64, Int64}
        if recipe.format.ktx2? && (km = recipe.ktx2_mode)
          bw = km == Luster::Ktx2Mode::UastcHdr6x6i ? 6_i64 : 4_i64
          irr_vram = ((recipe.irradiance_width.to_i64 + bw - 1) // bw) * ((recipe.irradiance_height.to_i64 + bw - 1) // bw) * 16_i64
          rad_vram = rad_mips.sum do |mip|
            ((mip.width.to_i64 + bw - 1) // bw) * ((mip.height.to_i64 + bw - 1) // bw) * 16_i64
          end
          {irr_vram, rad_vram}
        else
          irr_vram = recipe.irradiance_width.to_i64 * recipe.irradiance_height.to_i64 * 8_i64
          rad_vram = (recipe.radiance_width.to_i64 * recipe.radiance_height.to_i64 * 8_i64 * 4_i64) // 3_i64
          {irr_vram, rad_vram}
        end
      end

      private def self.estimate_sky_cubemap_vram(recipe : Recipe, levels : Array(Array(Luster::Image))) : Int64
        if km = recipe.sky_ktx2_mode
          bw = km == Luster::Ktx2Mode::UastcHdr6x6i ? 6_i64 : 4_i64
          levels.sum do |faces|
            faces.sum do |face|
              ((face.width.to_i64 + bw - 1) // bw) * ((face.height.to_i64 + bw - 1) // bw) * 16_i64
            end
          end
        else
          levels.sum do |faces|
            faces.sum { |face| face.width.to_i64 * face.height.to_i64 * 8_i64 }
          end
        end
      end

      private def self.write_sky_cubemap(
        path : String,
        levels : Array(Array(Luster::Image)),
        format : Luster::Format,
        ktx2_mode : Luster::Ktx2Mode? = nil,
        ktx2_quality : Int32 = 85,
      ) : Nil
        if format.ktx2? && (km = ktx2_mode)
          Luster.atomic_write(path) do |io|
            Luster::Codec::BasisU.encode_ktx2_hdr(levels, io, mode: km, quality: ktx2_quality, gen_mips: false)
          end
        else
          Luster.write_gpu_container(
            path,
            levels,
            format: format,
            pixel_format: Luster::GPUPixelFormat::RGBA16F,
            supercompression: Luster::Codec::KTX2::Supercompression::Zlib,
            atomic: true
          )
        end
      end

      private def self.sky_hash33(px : Float64, py : Float64, pz : Float64) : {Float64, Float64, Float64}
        dx = ::Math.sin(px * 127.1 + py * 311.7 + pz * 74.7) * 43758.5453123
        dy = ::Math.sin(px * 269.5 + py * 183.3 + pz * 246.1) * 43758.5453123
        dz = ::Math.sin(px * 113.5 + py * 271.9 + pz * 124.6) * 43758.5453123
        {NoiseMath.fract(dx), NoiseMath.fract(dy), NoiseMath.fract(dz)}
      end

      private def self.sky_hash31(px : Float64, py : Float64, pz : Float64) : Float64
        x = NoiseMath.fract(px * 443.897)
        y = NoiseMath.fract(py * 441.423)
        z = NoiseMath.fract(pz * 437.195)
        d = x * (y + 19.19) + y * (z + 19.19) + z * (x + 19.19)
        x += d
        y += d
        z += d
        NoiseMath.fract((x + y) * z)
      end

      private def self.sky_grad_dot(cx : Float64, cy : Float64, cz : Float64, fx : Float64, fy : Float64, fz : Float64) : Float64
        hx, hy, hz = sky_hash33(cx, cy, cz)
        rx = hx * 2.0 - 1.0
        ry = hy * 2.0 - 1.0
        rz = hz * 2.0 - 1.0
        len2 = rx * rx + ry * ry + rz * rz
        if len2 > 1e-5
          inv = 1.0 / ::Math.sqrt(len2)
          rx * inv * fx + ry * inv * fy + rz * inv * fz
        else
          fy
        end
      end

      private def self.sky_gnoise3(px : Float64, py : Float64, pz : Float64) : Float64
        ix = px.floor
        iy = py.floor
        iz = pz.floor
        fx = px - ix
        fy = py - iy
        fz = pz - iz

        ux = fx * fx * fx * (fx * (fx * 6.0 - 15.0) + 10.0)
        uy = fy * fy * fy * (fy * (fy * 6.0 - 15.0) + 10.0)
        uz = fz * fz * fz * (fz * (fz * 6.0 - 15.0) + 10.0)

        n000 = sky_grad_dot(ix, iy, iz, fx, fy, fz)
        n100 = sky_grad_dot(ix + 1.0, iy, iz, fx - 1.0, fy, fz)
        n010 = sky_grad_dot(ix, iy + 1.0, iz, fx, fy - 1.0, fz)
        n110 = sky_grad_dot(ix + 1.0, iy + 1.0, iz, fx - 1.0, fy - 1.0, fz)
        n001 = sky_grad_dot(ix, iy, iz + 1.0, fx, fy, fz - 1.0)
        n101 = sky_grad_dot(ix + 1.0, iy, iz + 1.0, fx - 1.0, fy, fz - 1.0)
        n011 = sky_grad_dot(ix, iy + 1.0, iz + 1.0, fx, fy - 1.0, fz - 1.0)
        n111 = sky_grad_dot(ix + 1.0, iy + 1.0, iz + 1.0, fx - 1.0, fy - 1.0, fz - 1.0)

        nx00 = NoiseMath.mix(n000, n100, ux)
        nx10 = NoiseMath.mix(n010, n110, ux)
        nx01 = NoiseMath.mix(n001, n101, ux)
        nx11 = NoiseMath.mix(n011, n111, ux)
        NoiseMath.mix(NoiseMath.mix(nx00, nx10, uy), NoiseMath.mix(nx01, nx11, uy), uz) * 1.15
      end

      private def self.sky_fbm6(px : Float64, py : Float64, pz : Float64) : Float64
        v = 0.0
        a = 0.5
        x = px
        y = py
        z = pz
        6.times do
          v += a * (sky_gnoise3(x, y, z) * 0.5 + 0.5)
          x = x * 2.05 + 13.7
          y = y * 2.05 - 7.3
          z = z * 2.05 + 5.1
          a *= 0.5
        end
        (v / 0.984375).clamp(0.0, 1.0)
      end

      private def self.sky_ridged_fbm5(px : Float64, py : Float64, pz : Float64) : Float64
        sum = 0.0
        amp = 0.5
        weight = 1.0
        x = px
        y = py
        z = pz
        5.times do
          n = 1.0 - sky_gnoise3(x, y, z).abs
          n = n * n * weight
          weight = (n * 1.85).clamp(0.15, 1.0)
          sum += n * amp
          x = x * 2.13 + 19.1
          y = y * 2.13 + 3.7
          z = z * 2.13 - 11.4
          amp *= 0.5
        end
        (sum / 0.96875).clamp(0.0, 1.0)
      end

      private def self.sky_star_layer_aa(
        dx : Float64,
        dy : Float64,
        dz : Float64,
        scale : Float64,
        threshold : Float64,
        brightness : Float64,
        px_rad : Float64,
      ) : {Float64, Float64, Float64}
        px = dx * scale
        py = dy * scale
        pz = dz * scale
        cx = px.floor
        cy = py.floor
        cz = pz.floor
        h = sky_hash31(cx, cy, cz)
        return {0.0, 0.0, 0.0} if h < threshold

        rx, ry, rz = sky_hash33(cx + 11.3, cy + 27.9, cz + 43.1)
        fx = (px - cx - 0.5) - (rx - 0.5) * 0.60
        fy = (py - cy - 0.5) - (ry - 0.5) * 0.60
        fz = (pz - cz - 0.5) - (rz - 0.5) * 0.60
        d = ::Math.sqrt(fx * fx + fy * fy + fz * fz)
        r_soft = Math.max(0.09, px_rad * scale * 1.35)
        core = 1.0 - NoiseMath.smoothstep(0.01, r_soft, d)
        core = core * core
        temp = sky_hash31(cx + 7.0, cy + 13.0, cz + 19.0)
        lum = (0.40 + 0.60 * NoiseMath.fract(h * 93.7)) * core * brightness
        {
          NoiseMath.mix(0.68, 1.0, temp) * lum,
          NoiseMath.mix(0.82, 0.88, temp) * lum,
          NoiseMath.mix(1.0, 0.68, temp) * lum,
        }
      end

      private def self.write_hdr_image(
        path : String,
        mips : Array(Luster::Image),
        format : Luster::Format,
        ktx2_mode : Luster::Ktx2Mode? = nil,
        ktx2_quality : Int32 = 85,
      ) : Nil
        if format.ktx2?
          if km = ktx2_mode
            Luster.atomic_write(path) do |io|
              Luster::Codec::BasisU.encode_ktx2_hdr(
                mips.map { |m| [m] },
                io,
                mode: km,
                quality: ktx2_quality,
                gen_mips: false
              )
            end
          else
            Luster.atomic_write(path) do |io|
              Luster.encode_gpu_container(
                mips,
                io,
                format: Luster::Format::KTX2,
                pixel_format: Luster::GPUPixelFormat::RGBA16F,
                supercompression: Luster::Codec::KTX2::Supercompression::Zlib
              )
            end
          end
        else
          Luster.write(path, mips.first, format: Luster::Format::HDR, atomic: true)
        end
      end
    end
  end
end
