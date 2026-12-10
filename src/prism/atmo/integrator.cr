require "json"
require "luster"
require "../parallel"
require "../bake/godot_import"
require "./recipe"

module Prism
  module Atmo
    struct AtmoResult
      include JSON::Serializable

      getter name : String
      getter transmittance_path : String
      getter multiscatter_path : String
      getter include_path : String?
      getter import_paths : Array(String)
      getter transmittance_size : Array(Int32)
      getter multiscatter_size : Array(Int32)
      getter format : String
      getter total_disk_bytes : Int64
      getter elapsed_ms : Float64

      def initialize(
        @name : String,
        @transmittance_path : String,
        @multiscatter_path : String,
        @include_path : String?,
        @import_paths : Array(String),
        @transmittance_size : Array(Int32),
        @multiscatter_size : Array(Int32),
        @format : String,
        @total_disk_bytes : Int64,
        @elapsed_ms : Float64,
      )
      end
    end

    # Precomputes Bruneton / Hillaire planetary transmittance and multi-scattering LUTs
    # in `Float64`, outputting linear `RGBA16F` `.ktx2` or Radiance `.hdr` images plus
    # an optional matching `.gdshaderinc` sampling library.
    module Integrator
      TRANSMITTANCE_STEPS  = 40
      MULTISCATTER_SAMPLES = 64
      MULTISCATTER_STEPS   = 20
      GOLDEN_ANGLE         = ::Math::PI * (3.0 - ::Math.sqrt(5.0))
      FOUR_PI              = 4.0 * ::Math::PI

      def self.bake(
        recipe : Recipe,
        output_dir : String,
        include_dir : String? = nil,
        jobs : Int32 = Parallel.default_jobs,
        res_root : String? = nil,
      ) : AtmoResult
        started = Time.instant

        trans_img = bake_transmittance(recipe, jobs)
        multi_img = bake_multiscatter(recipe, trans_img, jobs)

        ext = recipe.format.extension
        trans_path = File.expand_path("#{recipe.name}_transmittance#{ext}", output_dir)
        multi_path = File.expand_path("#{recipe.name}_multiscatter#{ext}", output_dir)

        write_hdr_lut(trans_path, trans_img, recipe.format)
        write_hdr_lut(multi_path, multi_img, recipe.format)

        import_paths = [] of String
        if recipe.emit_godot_import?
          import_paths << Bake::GodotImport.write_hdr_lut_import(trans_path, res_root: res_root)
          import_paths << Bake::GodotImport.write_hdr_lut_import(multi_path, res_root: res_root)
        end

        inc_path : String? = nil
        if recipe.emit_gdshaderinc?
          target_inc_dir = include_dir || output_dir
          p = File.expand_path("#{recipe.name}_atmo.gdshaderinc", target_inc_dir)
          Luster.atomic_write(p) { |io| io.print(generate_gdshaderinc(recipe)) }
          inc_path = p
        end

        total_bytes = File.size(trans_path).to_i64 + File.size(multi_path).to_i64
        elapsed_ms = (Time.instant - started).total_milliseconds.round(2)

        AtmoResult.new(
          name: recipe.name,
          transmittance_path: trans_path,
          multiscatter_path: multi_path,
          include_path: inc_path,
          import_paths: import_paths,
          transmittance_size: [trans_img.width, trans_img.height],
          multiscatter_size: [multi_img.width, multi_img.height],
          format: recipe.format.label,
          total_disk_bytes: total_bytes,
          elapsed_ms: elapsed_ms
        )
      end

      def self.bake_transmittance(recipe : Recipe, jobs : Int32 = Parallel.default_jobs) : Luster::Image
        w, h = recipe.transmittance_size
        img = Luster::Image.new(w, h, Luster::ColorSpace::HDR)
        pix = img.pixels

        rp = recipe.planet_radius_km
        ra = recipe.top_radius_km
        horizon = ::Math.sqrt(Math.max(ra * ra - rp * rp, 0.0))

        Parallel.each_index(h, jobs: jobs) do |y|
          x_r = y.to_f64 / (h - 1).to_f64
          rho = horizon * x_r
          r = ::Math.sqrt(rho * rho + rp * rp)
          d_min = ra - r
          d_max = rho + horizon
          row_base = y * w * 4

          w.times do |x|
            x_mu = x.to_f64 / (w - 1).to_f64
            d = d_min + x_mu * (d_max - d_min)
            mu = d <= 1e-8 ? 1.0 : ((horizon * horizon - rho * rho - d * d) / (2.0 * r * d)).clamp(-1.0, 1.0)

            tr = integrate_transmittance(recipe, r, mu)
            idx = row_base + x * 4
            pix[idx] = tr.x.to_f32
            pix[idx + 1] = tr.y.to_f32
            pix[idx + 2] = tr.z.to_f32
            pix[idx + 3] = 1.0_f32
          end
        end

        img
      end

      def self.bake_multiscatter(
        recipe : Recipe,
        transmittance_img : Luster::Image,
        jobs : Int32 = Parallel.default_jobs,
      ) : Luster::Image
        w, h = recipe.multiscatter_size
        img = Luster::Image.new(w, h, Luster::ColorSpace::HDR)
        pix = img.pixels

        rp = recipe.planet_radius_km
        ra = recipe.top_radius_km
        atmo_h = recipe.atmosphere_height_km
        dirs = fibonacci_sphere_directions(MULTISCATTER_SAMPLES)

        Parallel.each_index(h, jobs: jobs) do |y|
          v_unit = y.to_f64 / (h - 1).to_f64
          r = rp + v_unit * atmo_h
          pos = Vec3.new(0.0, 0.0, r)
          row_base = y * w * 4

          w.times do |x|
            u_unit = x.to_f64 / (w - 1).to_f64
            mu_s = (u_unit * 2.0 - 1.0).clamp(-1.0, 1.0)
            sin_s = ::Math.sqrt(Math.max(1.0 - mu_s * mu_s, 0.0))
            sun_dir = Vec3.new(sin_s, 0.0, mu_s)

            l_2nd = Vec3.new(0.0, 0.0, 0.0)
            f_ms = Vec3.new(0.0, 0.0, 0.0)

            dirs.each do |ray_dir|
              t_atmo = ray_sphere_exit(r, ray_dir.z, ra)
              next if t_atmo <= 0.0

              if r <= rp + 1e-6 && ray_dir.z < 0.0
                t_ground = 0.0
                hit_ground = true
              else
                t_ground = ray_sphere_enter(r, ray_dir.z, rp)
                hit_ground = t_ground >= 0.0
              end
              t_max = hit_ground ? Math.min(t_atmo, t_ground) : t_atmo
              dt = t_max / MULTISCATTER_STEPS.to_f64

              throughput = Vec3.new(1.0, 1.0, 1.0)
              dir_l = Vec3.new(0.0, 0.0, 0.0)
              dir_f = Vec3.new(0.0, 0.0, 0.0)

              if t_max > 0.0
                MULTISCATTER_STEPS.times do |step|
                  t = (step.to_f64 + 0.5) * dt
                  p = pos + ray_dir * t
                  r_p = p.length
                  alt = Math.max(r_p - rp, 0.0)

                  sigma_s, sigma_t = sample_medium(recipe, alt)
                  step_tr = (sigma_t * (-dt)).exp

                  p_up = p.normalize
                  mu_sun = p_up.dot(sun_dir)
                  sun_shadow = ray_intersects_sphere?(r_p, mu_sun, rp) ? 0.0 : 1.0
                  t_sun = sun_shadow > 0.0 ? sample_transmittance(recipe, transmittance_img, r_p, mu_sun) : Vec3.new(0.0, 0.0, 0.0)

                  in_scatter = t_sun * sigma_s * (1.0 / FOUR_PI)
                  # Energy-conserving analytical step integral (Hillaire 2020)
                  s_int = safe_step_integral(in_scatter, step_tr, sigma_t, dt)
                  f_int = safe_step_integral(sigma_s, step_tr, sigma_t, dt)

                  dir_l = dir_l + throughput * s_int
                  dir_f = dir_f + throughput * f_int
                  throughput = throughput * step_tr
                end
              end

              if hit_ground
                p_ground = pos + ray_dir * t_max
                n_ground = p_ground.normalize
                ndotl = Math.max(n_ground.dot(sun_dir), 0.0)
                if ndotl > 0.0
                  t_sun_g = sample_transmittance(recipe, transmittance_img, rp, ndotl)
                  ground_bounce = throughput * recipe.ground_albedo * t_sun_g * (ndotl / ::Math::PI)
                  dir_l = dir_l + ground_bounce
                end
              end

              l_2nd = l_2nd + dir_l
              f_ms = f_ms + dir_f
            end

            inv_n = 1.0 / MULTISCATTER_SAMPLES.to_f64
            l_avg = l_2nd * inv_n
            f_avg = (f_ms * inv_n).clamp(0.0, 0.99)
            psi_ms = Vec3.new(
              l_avg.x / Math.max(1.0 - f_avg.x, 1e-4),
              l_avg.y / Math.max(1.0 - f_avg.y, 1e-4),
              l_avg.z / Math.max(1.0 - f_avg.z, 1e-4)
            )

            idx = row_base + x * 4
            pix[idx] = psi_ms.x.to_f32
            pix[idx + 1] = psi_ms.y.to_f32
            pix[idx + 2] = psi_ms.z.to_f32
            pix[idx + 3] = 1.0_f32
          end
        end

        img
      end

      def self.sample_transmittance(recipe : Recipe, img : Luster::Image, r : Float64, mu : Float64) : Vec3
        rp = recipe.planet_radius_km
        ra = recipe.top_radius_km
        horizon = ::Math.sqrt(Math.max(ra * ra - rp * rp, 0.0))

        rc = r.clamp(rp, ra)
        rho = ::Math.sqrt(Math.max(rc * rc - rp * rp, 0.0))
        disc = rc * rc * (mu * mu - 1.0) + ra * ra
        d = Math.max(0.0, -rc * mu + ::Math.sqrt(Math.max(disc, 0.0)))
        d_min = ra - rc
        d_max = rho + horizon
        x_mu = (d_max - d_min) > 1e-8 ? ((d - d_min) / (d_max - d_min)).clamp(0.0, 1.0) : 0.0
        x_r = horizon > 1e-8 ? (rho / horizon).clamp(0.0, 1.0) : 0.0

        u = 0.5 / img.width.to_f64 + x_mu * (1.0 - 1.0 / img.width.to_f64)
        v = 0.5 / img.height.to_f64 + x_r * (1.0 - 1.0 / img.height.to_f64)
        bilinear_sample(img, u, v)
      end

      def self.generate_gdshaderinc(recipe : Recipe) : String
        rp = recipe.planet_radius_km
        ra = recipe.top_radius_km
        tw, th = recipe.transmittance_size
        mw, mh = recipe.multiscatter_size
        <<-GD
          // Generated by prism #{Prism::VERSION} (#{recipe.name})
          // Bruneton / Hillaire atmosphere LUT lookup helpers

          const float PRISM_ATMO_PLANET_RADIUS_KM = #{rp};
          const float PRISM_ATMO_TOP_RADIUS_KM = #{ra};
          const vec2 PRISM_ATMO_TRANSMITTANCE_SIZE = vec2(#{tw}.0, #{th}.0);
          const vec2 PRISM_ATMO_MULTISCATTER_SIZE = vec2(#{mw}.0, #{mh}.0);

          float prism_atmo_uv_from_unit(float x, float tex_dim) {
          \treturn 0.5 / tex_dim + x * (1.0 - 1.0 / tex_dim);
          }

          vec2 prism_atmo_transmittance_uv(float r_km, float mu) {
          \tfloat rp = PRISM_ATMO_PLANET_RADIUS_KM;
          \tfloat ra = PRISM_ATMO_TOP_RADIUS_KM;
          \tfloat H = sqrt(max(ra * ra - rp * rp, 0.0));
          \tfloat rc = clamp(r_km, rp, ra);
          \tfloat rho = sqrt(max(rc * rc - rp * rp, 0.0));
          \tfloat disc = rc * rc * (mu * mu - 1.0) + ra * ra;
          \tfloat d = max(0.0, -rc * mu + sqrt(max(disc, 0.0)));
          \tfloat d_min = ra - rc;
          \tfloat d_max = rho + H;
          \tfloat x_mu = (d_max - d_min) > 1e-6 ? clamp((d - d_min) / (d_max - d_min), 0.0, 1.0) : 0.0;
          \tfloat x_r = H > 1e-6 ? clamp(rho / H, 0.0, 1.0) : 0.0;
          \treturn vec2(
          \t\tprism_atmo_uv_from_unit(x_mu, PRISM_ATMO_TRANSMITTANCE_SIZE.x),
          \t\tprism_atmo_uv_from_unit(x_r, PRISM_ATMO_TRANSMITTANCE_SIZE.y)
          \t);
          }

          vec3 prism_atmo_sample_transmittance(sampler2D transmittance_lut, float r_km, float mu) {
          \treturn textureLod(transmittance_lut, prism_atmo_transmittance_uv(r_km, mu), 0.0).rgb;
          }

          vec3 prism_atmo_sample_multiscatter(sampler2D multiscatter_lut, float r_km, float mu_sun) {
          \tfloat u = clamp(mu_sun * 0.5 + 0.5, 0.0, 1.0);
          \tfloat v = clamp((r_km - PRISM_ATMO_PLANET_RADIUS_KM) / max(PRISM_ATMO_TOP_RADIUS_KM - PRISM_ATMO_PLANET_RADIUS_KM, 1e-4), 0.0, 1.0);
          \tvec2 uv = vec2(
          \t\tprism_atmo_uv_from_unit(u, PRISM_ATMO_MULTISCATTER_SIZE.x),
          \t\tprism_atmo_uv_from_unit(v, PRISM_ATMO_MULTISCATTER_SIZE.y)
          \t);
          \treturn textureLod(multiscatter_lut, uv, 0.0).rgb;
          }

          float prism_atmo_rayleigh_phase(float mu) {
          \treturn 3.0 / (16.0 * 3.14159265) * (1.0 + mu * mu);
          }

          float prism_atmo_henyey_greenstein(float mu, float g) {
          \tfloat g2 = g * g;
          \tfloat denom = max(1.0 + g2 - 2.0 * g * mu, 0.001);
          \treturn (1.0 - g2) / (4.0 * 3.14159265 * pow(denom, 1.5));
          }
          GD
      end

      private def self.integrate_transmittance(recipe : Recipe, r : Float64, mu : Float64) : Vec3
        ra = recipe.top_radius_km
        rp = recipe.planet_radius_km
        t_max = ray_sphere_exit(r, mu, ra)
        return Vec3.new(1.0, 1.0, 1.0) if t_max <= 0.0

        dt = t_max / TRANSMITTANCE_STEPS.to_f64
        sin_theta = ::Math.sqrt(Math.max(1.0 - mu * mu, 0.0))
        opt_depth = Vec3.new(0.0, 0.0, 0.0)

        TRANSMITTANCE_STEPS.times do |i|
          t = (i.to_f64 + 0.5) * dt
          px = sin_theta * t
          py = r + mu * t
          r_p = ::Math.sqrt(px * px + py * py)
          alt = Math.max(r_p - rp, 0.0)
          _sigma_s, sigma_t = sample_medium(recipe, alt)
          opt_depth = opt_depth + sigma_t * dt
        end

        (opt_depth * -1.0).exp
      end

      private def self.sample_medium(recipe : Recipe, altitude_km : Float64) : {Vec3, Vec3}
        d_r = ::Math.exp(-altitude_km / recipe.rayleigh_scale_height_km)
        d_m = ::Math.exp(-altitude_km / recipe.mie_scale_height_km)
        d_o = Math.max(0.0, 1.0 - (altitude_km - recipe.ozone_center_km).abs / recipe.ozone_width_km)

        sigma_s = recipe.rayleigh_scattering * d_r + recipe.mie_scattering * d_m
        sigma_t = recipe.rayleigh_scattering * d_r + recipe.mie_extinction * d_m + recipe.ozone_absorption * d_o
        {sigma_s, sigma_t}
      end

      private def self.safe_step_integral(val : Vec3, step_tr : Vec3, sigma_t : Vec3, dt : Float64) : Vec3
        Vec3.new(
          sigma_t.x > 1e-7 ? (val.x - val.x * step_tr.x) / sigma_t.x : val.x * dt,
          sigma_t.y > 1e-7 ? (val.y - val.y * step_tr.y) / sigma_t.y : val.y * dt,
          sigma_t.z > 1e-7 ? (val.z - val.z * step_tr.z) / sigma_t.z : val.z * dt
        )
      end

      private def self.ray_sphere_exit(r : Float64, mu : Float64, radius : Float64) : Float64
        disc = r * r * (mu * mu - 1.0) + radius * radius
        return 0.0 if disc <= 0.0
        Math.max(-r * mu + ::Math.sqrt(disc), 0.0)
      end

      private def self.ray_sphere_enter(r : Float64, mu : Float64, radius : Float64) : Float64
        disc = r * r * (mu * mu - 1.0) + radius * radius
        return -1.0 if disc < 0.0
        t = -r * mu - ::Math.sqrt(disc)
        t > 0.0 ? t : -1.0
      end

      private def self.ray_intersects_sphere?(r : Float64, mu : Float64, radius : Float64) : Bool
        mu < 0.0 && (r * r * (mu * mu - 1.0) + radius * radius) >= 0.0
      end

      private def self.fibonacci_sphere_directions(n : Int32) : Array(Vec3)
        Array.new(n) do |i|
          z = 1.0 - (2.0 * (i.to_f64 + 0.5) / n.to_f64)
          rad = ::Math.sqrt(Math.max(1.0 - z * z, 0.0))
          phi = GOLDEN_ANGLE * i.to_f64
          Vec3.new(rad * ::Math.cos(phi), rad * ::Math.sin(phi), z)
        end
      end

      private def self.bilinear_sample(img : Luster::Image, u : Float64, v : Float64) : Vec3
        fx = (u * img.width.to_f64 - 0.5).clamp(0.0, (img.width - 1).to_f64)
        fy = (v * img.height.to_f64 - 0.5).clamp(0.0, (img.height - 1).to_f64)

        x0 = fx.floor.to_i32
        y0 = fy.floor.to_i32
        x1 = Math.min(x0 + 1, img.width - 1)
        y1 = Math.min(y0 + 1, img.height - 1)
        tx = fx - x0.to_f64
        ty = fy - y0.to_f64

        c00 = img.pixel(x0, y0)
        c10 = img.pixel(x1, y0)
        c01 = img.pixel(x0, y1)
        c11 = img.pixel(x1, y1)

        r = mix2(c00[0].to_f64, c10[0].to_f64, c01[0].to_f64, c11[0].to_f64, tx, ty)
        g = mix2(c00[1].to_f64, c10[1].to_f64, c01[1].to_f64, c11[1].to_f64, tx, ty)
        b = mix2(c00[2].to_f64, c10[2].to_f64, c01[2].to_f64, c11[2].to_f64, tx, ty)
        Vec3.new(r, g, b)
      end

      private def self.mix2(c00 : Float64, c10 : Float64, c01 : Float64, c11 : Float64, tx : Float64, ty : Float64) : Float64
        m0 = c00 + (c10 - c00) * tx
        m1 = c01 + (c11 - c01) * tx
        m0 + (m1 - m0) * ty
      end

      private def self.write_hdr_lut(path : String, image : Luster::Image, format : Luster::Format) : Nil
        if format.ktx2?
          Luster.atomic_write(path) do |io|
            Luster.encode_gpu_container(
              [image],
              io,
              format: Luster::Format::KTX2,
              pixel_format: Luster::GPUPixelFormat::RGBA16F,
              supercompression: Luster::Codec::KTX2::Supercompression::Zlib
            )
          end
        else
          Luster.write(path, image, format: Luster::Format::HDR, atomic: true)
        end
      end
    end
  end
end
