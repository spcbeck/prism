require "json"
require "luster"
require "../parallel"
require "./recipe"
require "./presets"
require "./godot_import"

module Prism
  module Bake
    struct BakeResult
      include JSON::Serializable

      getter name : String
      getter output_path : String
      getter import_path : String?
      getter dimensions : Array(Int32)
      getter sheet_dimensions : Array(Int32)
      getter slice_layout : Array(Int32)?
      getter format : String
      getter disk_bytes : Int64
      getter rgba8_vram_bytes : Int64
      getter bc7_vram_bytes : Int64
      getter astc_vram_bytes : Int64
      getter elapsed_ms : Float64

      def initialize(
        @name : String,
        @output_path : String,
        @import_path : String?,
        @dimensions : Array(Int32),
        @sheet_dimensions : Array(Int32),
        @slice_layout : Array(Int32)?,
        @format : String,
        @disk_bytes : Int64,
        @rgba8_vram_bytes : Int64,
        @bc7_vram_bytes : Int64,
        @astc_vram_bytes : Int64,
        @elapsed_ms : Float64,
      )
      end
    end

    module Baker
      def self.render_image(recipe : Recipe, jobs : Int32 = Parallel.default_jobs) : Luster::Image
        if recipe.is_3d?
          render_3d_sheet(recipe, jobs)
        else
          render_2d(recipe, jobs)
        end
      end

      def self.bake(
        recipe : Recipe,
        output_dir : String,
        jobs : Int32 = Parallel.default_jobs,
        res_root : String? = nil,
      ) : BakeResult
        started = Time.instant
        image = render_image(recipe, jobs)

        out_path = File.expand_path(recipe.output_filename, output_dir)
        write_image(out_path, image, recipe.format, recipe.bit_depth)

        import_path : String? = nil
        if recipe.emit_godot_import?
          if recipe.is_3d?
            cols, rows = recipe.resolved_slice_layout
            import_path = GodotImport.write_3d_texture_import(
              out_path,
              cols: cols,
              rows: rows,
              vram_compress: recipe.vram_compress?,
              mipmaps: recipe.mipmaps?,
              res_root: res_root
            )
          else
            is_normal = recipe.normal_map?
            import_path = GodotImport.write_2d_texture_import(
              out_path,
              vram_compress: recipe.vram_compress?,
              mipmaps: recipe.mipmaps?,
              normal_map: is_normal,
              res_root: res_root
            )
          end
        end

        disk_bytes = File.size(out_path).to_i64
        vram = estimate_vram(recipe)
        elapsed_ms = (Time.instant - started).total_milliseconds.round(2)

        BakeResult.new(
          name: recipe.name,
          output_path: out_path,
          import_path: import_path,
          dimensions: recipe.dimensions,
          sheet_dimensions: [image.width, image.height],
          slice_layout: recipe.is_3d? ? [recipe.resolved_slice_layout[0], recipe.resolved_slice_layout[1]] : nil,
          format: recipe.format.label,
          disk_bytes: disk_bytes,
          rgba8_vram_bytes: recipe.mipmaps? ? vram.rgba8_mipmapped_bytes : vram.rgba8_bytes,
          bc7_vram_bytes: vram.bc7_bytes,
          astc_vram_bytes: vram.astc_4x4_bytes,
          elapsed_ms: elapsed_ms
        )
      end

      def self.render_2d(recipe : Recipe, jobs : Int32 = Parallel.default_jobs) : Luster::Image
        w = recipe.width
        h = recipe.height
        img = Luster::Image.new(w, h, Luster::ColorSpace::Linear)
        pix = img.pixels
        inv_w = 1.0 / w.to_f64
        inv_h = 1.0 / h.to_f64
        eps = 1.5 * inv_w

        preset = recipe.preset
        channels = recipe.channels

        Parallel.each_index(h, jobs: jobs) do |y|
          v = (y.to_f64 + 0.5) * inv_h
          row_base = y * w * 4
          w.times do |x|
            u = (x.to_f64 + 0.5) * inv_w
            r, g, b, a = if p = preset
                           Presets.eval_2d(p, u, v, eps)
                         elsif ch = channels
                           eval_custom_2d(ch, u, v)
                         else
                           {0.0, 0.0, 0.0, 1.0}
                         end
            idx = row_base + x * 4
            pix[idx] = r.clamp(0.0, 1.0).to_f32
            pix[idx + 1] = g.clamp(0.0, 1.0).to_f32
            pix[idx + 2] = b.clamp(0.0, 1.0).to_f32
            pix[idx + 3] = a.clamp(0.0, 1.0).to_f32
          end
        end

        img
      end

      def self.render_3d_sheet(recipe : Recipe, jobs : Int32 = Parallel.default_jobs) : Luster::Image
        w = recipe.width
        h = recipe.height
        d = recipe.depth
        cols, _rows = recipe.resolved_slice_layout
        sw = recipe.sheet_width
        sh = recipe.sheet_height

        preset = recipe.preset
        if preset == "stbn"
          return STBN.render_3d_sheet(w, h, d, cols, sw, sh, jobs: jobs)
        end

        img = Luster::Image.new(sw, sh, Luster::ColorSpace::Linear)
        pix = img.pixels
        inv_w = 1.0 / w.to_f64
        inv_h = 1.0 / h.to_f64
        inv_d = 1.0 / d.to_f64

        channels = recipe.channels

        Parallel.each_index(d, jobs: jobs) do |z|
          w_coord = (z.to_f64 + 0.5) * inv_d
          tile_x = z % cols
          tile_y = z // cols
          base_x = tile_x * w
          base_y = tile_y * h

          h.times do |y|
            v = (y.to_f64 + 0.5) * inv_h
            sheet_row = (base_y + y) * sw
            w.times do |x|
              u = (x.to_f64 + 0.5) * inv_w
              r, g, b, a = if p = preset
                             Presets.eval_3d(p, u, v, w_coord)
                           elsif ch = channels
                             eval_custom_3d(ch, u, v, w_coord)
                           else
                             {0.0, 0.0, 0.0, 1.0}
                           end
              idx = (sheet_row + base_x + x) * 4
              pix[idx] = r.clamp(0.0, 1.0).to_f32
              pix[idx + 1] = g.clamp(0.0, 1.0).to_f32
              pix[idx + 2] = b.clamp(0.0, 1.0).to_f32
              pix[idx + 3] = a.clamp(0.0, 1.0).to_f32
            end
          end
        end

        img
      end

      private def self.eval_custom_2d(channels : Hash(String, ChannelSpec), u : Float64, v : Float64) : {Float64, Float64, Float64, Float64}
        r = channels["r"]?.try { |s| eval_channel(s, u, v, 0.0) } || 0.0
        g = channels["g"]?.try { |s| eval_channel(s, u, v, 0.0) } || 0.0
        b = channels["b"]?.try { |s| eval_channel(s, u, v, 0.0) } || 0.0
        a = channels["a"]?.try { |s| eval_channel(s, u, v, 0.0) } || 1.0
        {r, g, b, a}
      end

      private def self.eval_custom_3d(channels : Hash(String, ChannelSpec), u : Float64, v : Float64, w : Float64) : {Float64, Float64, Float64, Float64}
        c3_has = false
        c3_key = {0, 0.0, 0.0, 0.0}
        c3_val = {0.0, 0.0, 0.0}
        fc3_has = false
        fc3_key = {0, 0, 0.0, 0.0, 0.0}
        fc3_val = {0.0, 0.0, 0.0, 0.0}

        ch_out = StaticArray(Float64, 4).new(0.0)
        ch_out[3] = 1.0

        {"r", "g", "b", "a"}.each_with_index do |key, ch_idx|
          spec = channels[key]?
          next unless spec

          ox, oy, oz = spec.offset
          su = u + ox
          sv = v + oy
          sw = w + oz

          raw = case spec.generator
                when "curl3_x", "curl3_y", "curl3_z", "curl3_mag"
                  period = Math.max(1, spec.period.round.to_i32)
                  k = {period, ox, oy, oz}
                  unless c3_has && c3_key == k
                    c3_val = NoiseMath.periodic_curl3(su, sv, sw, period)
                    c3_key = k
                    c3_has = true
                  end
                  curl3_component(spec.generator, c3_val)
                when "fbm_curl3_x", "fbm_curl3_y", "fbm_curl3_z", "fbm_curl3_mag"
                  period = Math.max(1, spec.period.round.to_i32)
                  k = {period, spec.octaves, ox, oy, oz}
                  unless fc3_has && fc3_key == k
                    fc3_val = NoiseMath.periodic_fbm_curl3(su, sv, sw, period, spec.octaves)
                    fc3_key = k
                    fc3_has = true
                  end
                  fbm_curl3_component(spec.generator, fc3_val)
                else
                  ch_out[ch_idx] = eval_channel(spec, u, v, w)
                  next
                end

          ch_out[ch_idx] = apply_channel_post(raw, spec)
        end

        {ch_out[0], ch_out[1], ch_out[2], ch_out[3]}
      end

      private def self.apply_channel_post(raw : Float64, spec : ChannelSpec) : Float64
        val = raw.clamp(0.0, 1.0)
        val = val ** spec.power if spec.power != 1.0
        val = 1.0 - val if spec.invert?
        NoiseMath.clamp01(val * spec.scale + spec.bias)
      end

      private def self.curl3_component(generator : String, tuple : {Float64, Float64, Float64}) : Float64
        cx, cy, cz = tuple
        case generator
        when "curl3_x" then (cx * 0.42).clamp(-1.0, 1.0) * 0.5 + 0.5
        when "curl3_y" then (cy * 0.42).clamp(-1.0, 1.0) * 0.5 + 0.5
        when "curl3_z" then (cz * 0.42).clamp(-1.0, 1.0) * 0.5 + 0.5
        else
          NoiseMath.clamp01(::Math.sqrt(cx * cx + cy * cy + cz * cz) * 0.42)
        end
      end

      private def self.fbm_curl3_component(generator : String, tuple : {Float64, Float64, Float64, Float64}) : Float64
        nx, ny, nz, mag = tuple
        case generator
        when "fbm_curl3_x" then nx * 0.5 + 0.5
        when "fbm_curl3_y" then ny * 0.5 + 0.5
        when "fbm_curl3_z" then nz * 0.5 + 0.5
        else                    mag
        end
      end

      private def self.eval_channel(spec : ChannelSpec, u : Float64, v : Float64, w : Float64) : Float64
        ox, oy, oz = spec.offset
        su = u + ox
        sv = v + oy
        sw = w + oz

        raw = case spec.generator
              when "perlin2"
                NoiseMath.perlin_fbm2(su, sv, spec.period, spec.octaves)
              when "gnoise2"
                py = spec.period_y || spec.period
                NoiseMath.gnoise2_periodic_aniso(su, sv, spec.period, py) * 0.5 + 0.5
              when "worley2"
                NoiseMath.worley_fbm2(su, sv, spec.period, spec.octaves)
              when "worley2_edge"
                NoiseMath.worley2_edge_periodic(su, sv, spec.period)[1]
              when "ridged2"
                py = spec.period_y || spec.period
                NoiseMath.ridged_fbm2_aniso(su, sv, spec.period, py, spec.octaves)
              when "value3"
                NoiseMath.periodic_fbm3(su, sv, sw, Math.max(1, spec.period.round.to_i32), spec.octaves)
              when "perlin3"
                NoiseMath.periodic_perlin3(su, sv, sw, Math.max(1, spec.period.round.to_i32))
              when "worley3"
                NoiseMath.periodic_worley3(su, sv, sw, Math.max(1, spec.period.round.to_i32))
              when "curl3_x", "curl3_y", "curl3_z", "curl3_mag"
                eval_curl3_channel(spec.generator, su, sv, sw, Math.max(1, spec.period.round.to_i32))
              when "fbm_curl3_x", "fbm_curl3_y", "fbm_curl3_z", "fbm_curl3_mag"
                eval_fbm_curl3_channel(spec.generator, su, sv, sw, Math.max(1, spec.period.round.to_i32), spec.octaves)
              when "constant"
                spec.value
              else
                raise BakeError.new("Unsupported channel generator '#{spec.generator}'")
              end

        apply_channel_post(raw, spec)
      end

      private def self.eval_curl3_channel(generator : String, u : Float64, v : Float64, w : Float64, period : Int32) : Float64
        curl3_component(generator, NoiseMath.periodic_curl3(u, v, w, period))
      end

      private def self.eval_fbm_curl3_channel(generator : String, u : Float64, v : Float64, w : Float64, period : Int32, octaves : Int32) : Float64
        fbm_curl3_component(generator, NoiseMath.periodic_fbm_curl3(u, v, w, period, octaves))
      end

      private def self.write_image(path : String, image : Luster::Image, format : Luster::Format, bit_depth : Int32) : Nil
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
          Luster.write(path, image, format: format, bit_depth: bit_depth, lossless: true, atomic: true)
        end
      end

      private def self.estimate_vram(recipe : Recipe) : Luster::VramEstimate
        if recipe.is_3d?
          Luster::VramEstimate.from_dimensions(
            recipe.width,
            recipe.height,
            has_alpha: true,
            face_count: recipe.depth,
            mip_levels: recipe.mipmaps? ? nil : 1
          )
        else
          Luster::VramEstimate.from_dimensions(
            recipe.width,
            recipe.height,
            has_alpha: true,
            face_count: 1,
            mip_levels: recipe.mipmaps? ? nil : 1
          )
        end
      end
    end
  end
end
