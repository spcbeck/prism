require "../math/noise"

module Prism
  module Bake
    module Presets
      NAMES = [
        "vfx_noise",
        "hyperspace",
        "molten_crust",
        "micro_detail",
        "cloud_shape",
        "cloud_lighting",
        "nebula_volume",
        "nebula_curl",
        "planet_detail",
        "stbn",
      ]

      def self.exists?(name : String) : Bool
        NAMES.includes?(name.strip.downcase)
      end

      def self.default_dimensions(name : String) : Array(Int32)
        case name.strip.downcase
        when "micro_detail"  then [256, 256]
        when "nebula_volume" then [64, 64, 64]
        when "stbn"          then [64, 64, 64]
        when "nebula_curl"   then [128, 128, 128]
        when "vfx_noise", "hyperspace", "molten_crust", "cloud_shape", "cloud_lighting", "planet_detail"
          [512, 512]
        else
          raise ValidationError.new("Unknown bake preset '#{name}' (available: #{NAMES.join(", ")})")
        end
      end

      def self.recipe_for(
        name : String,
        dimensions : Array(Int32)? = nil,
        format : Luster::Format = Luster::Format::PNG,
        bit_depth : Int32 = 8,
        emit_godot_import : Bool = false,
      ) : Recipe
        key = name.strip.downcase
        raise ValidationError.new("Unknown bake preset '#{name}' (available: #{NAMES.join(", ")})") unless exists?(key)
        dims = dimensions || default_dimensions(key)
        is_stbn = key == "stbn"
        Recipe.new(
          name: key,
          preset: key,
          dimensions: dims,
          format: format,
          bit_depth: bit_depth,
          emit_godot_import: emit_godot_import,
          vram_compress: !is_stbn,
          mipmaps: is_stbn ? false : nil
        )
      end

      def self.eval_2d(preset : String, u : Float64, v : Float64, eps : Float64) : {Float64, Float64, Float64, Float64}
        case preset
        when "vfx_noise"
          r = NoiseMath.perlin_fbm2(u, v, 4.0, 5)
          g = NoiseMath.worley_fbm2(u, v, 4.0, 3)
          b = NoiseMath.ridged_fbm2(u + 0.19, v + 0.47, 6.0, 4)
          w_e = 1.0 - NoiseMath.worley2_edge_periodic(u + 0.31, v + 0.73, 12.0)[0]
          p_e = NoiseMath.gnoise2_periodic(u, v, 24.0) * 0.5 + 0.5
          a = NoiseMath.clamp01(w_e * 0.55 + p_e * 0.45)
          {r, g, b, a}
        when "hyperspace"
          warp_r = NoiseMath.perlin_fbm2(u, v, 3.0, 3)
          warp_i = NoiseMath.perlin_fbm2(u + 0.37, v + 0.61, 3.0, 3)
          wu = NoiseMath.fract(u + (warp_r - 0.5) * 0.14)
          wv = NoiseMath.fract(v + (warp_i - 0.5) * 0.14)
          clouds = NoiseMath.perlin_fbm2(wu, wv, 4.0, 6)
          fibers = NoiseMath.ridged_fbm2_aniso(u + 0.13, v + 0.29, 16.0, 4.0, 4)
          rifts = NoiseMath.ridged_fbm2_aniso(wu + 0.53, wv + 0.17, 12.0, 6.0, 4) ** 1.6
          {warp_r, clouds, fibers, NoiseMath.clamp01(rifts)}
        when "molten_crust"
          h = eval_basalt_height(u, v)
          hxp = eval_basalt_height(NoiseMath.fract(u + eps), v)
          hxn = eval_basalt_height(NoiseMath.fract(u - eps), v)
          hyp = eval_basalt_height(u, NoiseMath.fract(v + eps))
          hyn = eval_basalt_height(u, NoiseMath.fract(v - eps))
          nx = (-(hxp - hxn) * 10.0).clamp(-0.95, 0.95)
          ny = (-(hyp - hyn) * 10.0).clamp(-0.95, 0.95)

          wu = NoiseMath.perlin_fbm2(u, v, 4.0, 3) * 0.045
          wv = NoiseMath.perlin_fbm2(u + 0.41, v + 0.23, 4.0, 3) * 0.045
          c1 = NoiseMath.worley2_edge_periodic(NoiseMath.fract(u + wu), NoiseMath.fract(v + wv), 5.0)
          c2 = NoiseMath.worley2_edge_periodic(NoiseMath.fract(u + 0.27 - wu), NoiseMath.fract(v + 0.63 - wv), 11.0)
          crack1 = NoiseMath.smoothstep(0.16, 0.0, c1[1])
          crack2 = NoiseMath.smoothstep(0.14, 0.0, c2[1]) * 0.65
          crack = NoiseMath.clamp01(Math.max(crack1, crack2))
          {nx * 0.5 + 0.5, ny * 0.5 + 0.5, crack, h}
        when "micro_detail"
          h = eval_micro_height(u, v)
          hxp = eval_micro_height(NoiseMath.fract(u + eps), v)
          hxn = eval_micro_height(NoiseMath.fract(u - eps), v)
          hyp = eval_micro_height(u, NoiseMath.fract(v + eps))
          hyn = eval_micro_height(u, NoiseMath.fract(v - eps))
          nx = (-(hxp - hxn) * 6.5).clamp(-0.85, 0.85)
          ny = (-(hyp - hyn) * 6.5).clamp(-0.85, 0.85)
          scratch = (1.0 - NoiseMath.gnoise2_periodic_aniso(u + 0.61, v + 0.27, 16.0, 4.0).abs) ** 5.0
          scratch_val = NoiseMath.clamp01(scratch * 0.7 + h * 0.3)
          {nx * 0.5 + 0.5, ny * 0.5 + 0.5, h, scratch_val}
        when "cloud_shape"
          billow = eval_cloud_billow(u, v)
          ridge = NoiseMath.ridged_fbm2(u + 0.23, v + 0.61, 6.0, 4)
          wx = NoiseMath.perlin_fbm2(u + 0.11, v + 0.37, 3.0, 3)
          wy = NoiseMath.perlin_fbm2(u + 0.59, v + 0.19, 3.0, 3)
          {billow, ridge, wx, wy}
        when "cloud_lighting"
          bxp = eval_cloud_billow(NoiseMath.fract(u + eps), v)
          bxn = eval_cloud_billow(NoiseMath.fract(u - eps), v)
          byp = eval_cloud_billow(u, NoiseMath.fract(v + eps))
          byn = eval_cloud_billow(u, NoiseMath.fract(v - eps))
          gx = ((bxp - bxn) * 14.0).clamp(-1.0, 1.0)
          gy = ((byp - byn) * 14.0).clamp(-1.0, 1.0)
          cav_w = 1.0 - NoiseMath.worley2_edge_periodic(u, v, 3.0)[0]
          cav_p = NoiseMath.perlin_fbm2(u, v, 2.0, 3)
          cavity = NoiseMath.clamp01(cav_w * 0.55 + cav_p * 0.45)
          ero_w = 1.0 - NoiseMath.worley2_edge_periodic(u + 0.31, v + 0.73, 12.0)[0]
          ero_p = NoiseMath.gnoise2_periodic(u, v, 24.0) * 0.5 + 0.5
          erode = NoiseMath.clamp01(ero_w * 0.60 + ero_p * 0.40)
          {gx * 0.5 + 0.5, gy * 0.5 + 0.5, cavity, erode}
        when "planet_detail"
          peps = eps / 1.5
          hc = eval_planet_detail_height(u, v)
          hxp = eval_planet_detail_height(NoiseMath.fract(u + peps), v)
          hxn = eval_planet_detail_height(NoiseMath.fract(u - peps), v)
          hyp = eval_planet_detail_height(u, NoiseMath.fract(v + peps))
          hyn = eval_planet_detail_height(u, NoiseMath.fract(v - peps))
          dx = (hxp - hxn) * 3.8
          dy = (hyp - hyn) * 3.8
          inv_len = 1.0 / ::Math.sqrt(dx * dx + dy * dy + 1.0)
          nx = -dx * inv_len
          ny = -dy * inv_len
          roughness = (0.84 - (hc - 0.5) * 0.24 + dx.abs * 0.12).clamp(0.58, 0.98)
          {nx * 0.5 + 0.5, ny * 0.5 + 0.5, hc, roughness}
        else
          raise BakeError.new("Preset '#{preset}' is not a 2D preset")
        end
      end

      def self.eval_3d(preset : String, u : Float64, v : Float64, w : Float64) : {Float64, Float64, Float64, Float64}
        case preset
        when "nebula_volume"
          p_base = NoiseMath.periodic_fbm3(u, v, w, 4, 3)
          w_macro = NoiseMath.periodic_worley3(u, v, w, 4)
          w_mid = NoiseMath.periodic_worley3(u + 0.13, v + 0.27, w + 0.41, 8)
          w_fine = NoiseMath.periodic_worley3(u + 0.51, v + 0.19, w + 0.73, 16)

          billow = NoiseMath.smoothstep(0.18, 0.88, NoiseMath.mix(p_base, w_macro, 0.38))

          wx = (NoiseMath.periodic_value3(u + 0.11, v + 0.37, w + 0.61, 4) - 0.5) * 0.28
          wy = (NoiseMath.periodic_value3(u + 0.43, v + 0.79, w + 0.17, 4) - 0.5) * 0.28
          wz = (NoiseMath.periodic_value3(u + 0.83, v + 0.23, w + 0.53, 4) - 0.5) * 0.28
          ridge_a = 1.0 - (NoiseMath.periodic_fbm3(u + wx, v + wy, w + wz, 4, 3) * 2.0 - 1.0).abs
          tendrils = NoiseMath.smoothstep(0.32, 0.94, ridge_a.clamp(0.0, 1.0) ** 1.45)

          erosion = NoiseMath.mix(w_mid, w_fine, 0.35)
          detail = NoiseMath.clamp01(NoiseMath.periodic_fbm3(u * 2.0 + wx * 0.5, v * 2.0 + wy * 0.5, w * 2.0 + wz * 0.5, 8, 3) * 0.55 + w_fine * 0.45)
          {billow, tendrils, erosion, detail}
        when "nebula_curl"
          cx, cy, cz, mag = NoiseMath.periodic_fbm_curl3(u, v, w, 4, 2)
          {cx * 0.5 + 0.5, cy * 0.5 + 0.5, cz * 0.5 + 0.5, mag}
        else
          raise BakeError.new("Preset '#{preset}' is not a 3D preset")
        end
      end

      private def self.eval_basalt_height(u : Float64, v : Float64) : Float64
        v1 = NoiseMath.worley2_edge_periodic(u, v, 5.0)
        v2 = NoiseMath.worley2_edge_periodic(u + 0.27, v + 0.63, 11.0)
        plate_bevel = NoiseMath.smoothstep(0.0, 0.16, v1[1]) * 0.65 + NoiseMath.smoothstep(0.0, 0.18, v2[1]) * 0.35
        crag = NoiseMath.ridged_fbm2(u + 0.13, v + 0.41, 8.0, 4)
        grit = NoiseMath.perlin_fbm2(u + 0.71, v + 0.29, 16.0, 3)
        NoiseMath.clamp01(plate_bevel * 0.48 + crag * 0.34 + grit * 0.18)
      end

      private def self.eval_micro_height(u : Float64, v : Float64) : Float64
        brush_a = NoiseMath.gnoise2_periodic_aniso(u, v, 24.0, 6.0) * 0.5 + 0.5
        brush_b = NoiseMath.gnoise2_periodic_aniso(u + 0.37, v + 0.19, 48.0, 12.0) * 0.5 + 0.5
        grit = NoiseMath.perlin_fbm2(u + 0.11, v + 0.53, 32.0, 3)
        scratch = (1.0 - NoiseMath.gnoise2_periodic_aniso(u + 0.61, v + 0.27, 16.0, 4.0).abs) ** 6.0
        NoiseMath.clamp01(brush_a * 0.35 + brush_b * 0.25 + grit * 0.28 + scratch * 0.12)
      end

      private def self.eval_cloud_billow(u : Float64, v : Float64) : Float64
        p = NoiseMath.perlin_fbm2(u, v, 4.0, 5)
        w = NoiseMath.worley_fbm2(u, v, 4.0, 3)
        pw = NoiseMath.clamp01((p - (1.0 - w) * 0.38) / 0.68)
        NoiseMath.clamp01(NoiseMath.mix(pw, w, 0.28))
      end

      private def self.eval_planet_detail_height(u : Float64, v : Float64) : Float64
        base = NoiseMath.perlin_fbm2(u, v, 8.0, 5)
        ridge = NoiseMath.ridged_fbm2(u + 0.17, v + 0.43, 10.0, 4)
        c1 = NoiseMath.micro_crater_periodic(u, v, 6.0)
        c2 = NoiseMath.micro_crater_periodic(u + 0.31, v + 0.19, 14.0)
        NoiseMath.clamp01(0.5 + (base - 0.5) * 0.45 + (ridge - 0.45) * 0.35 + c1 * 0.28 + c2 * 0.16)
      end
    end
  end
end
