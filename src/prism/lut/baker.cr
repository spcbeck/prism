require "json"
require "luster"
require "../parallel"
require "../bake/godot_import"
require "./cube_parser"
require "./recipe"

module Prism
  module Lut
    struct LutResult
      include JSON::Serializable

      getter name : String
      getter output_path : String
      getter import_path : String?
      getter size : Int32
      getter layout : String
      getter sheet_dimensions : Array(Int32)
      getter slice_layout : Array(Int32)?
      getter format : String
      getter disk_bytes : Int64
      getter rgba8_vram_bytes : Int64
      getter elapsed_ms : Float64

      def initialize(
        @name : String,
        @output_path : String,
        @import_path : String?,
        @size : Int32,
        @layout : String,
        @sheet_dimensions : Array(Int32),
        @slice_layout : Array(Int32)?,
        @format : String,
        @disk_bytes : Int64,
        @rgba8_vram_bytes : Int64,
        @elapsed_ms : Float64,
      )
      end
    end

    module Baker
      def self.apply_grade(r : Float64, g : Float64, b : Float64, grade : GradeParams) : {Float64, Float64, Float64}
        cr = r
        cg = g
        cb = b

        if grade.exposure.abs > 1e-6
          exp_mult = 2.0 ** grade.exposure
          cr *= exp_mult
          cg *= exp_mult
          cb *= exp_mult
        end

        if grade.temperature.abs > 1e-6 || grade.tint.abs > 1e-6
          cr *= (1.0 + grade.temperature * 0.35 + grade.tint * 0.12).clamp(0.4, 2.0)
          cg *= (1.0 - grade.tint * 0.24).clamp(0.4, 2.0)
          cb *= (1.0 - grade.temperature * 0.35 + grade.tint * 0.12).clamp(0.4, 2.0)
        end

        cr = grade_lgg_channel(cr, grade.lift[0], grade.gamma[0], grade.gain[0])
        cg = grade_lgg_channel(cg, grade.lift[1], grade.gamma[1], grade.gain[1])
        cb = grade_lgg_channel(cb, grade.lift[2], grade.gamma[2], grade.gain[2])

        if (grade.contrast - 1.0).abs > 1e-6
          cr = (cr - 0.5) * grade.contrast + 0.5
          cg = (cg - 0.5) * grade.contrast + 0.5
          cb = (cb - 0.5) * grade.contrast + 0.5
        end

        if (grade.saturation - 1.0).abs > 1e-6
          luma = cr * 0.2126 + cg * 0.7152 + cb * 0.0722
          cr = luma + (cr - luma) * grade.saturation
          cg = luma + (cg - luma) * grade.saturation
          cb = luma + (cb - luma) * grade.saturation
        end

        if has_split_tint?(grade)
          luma = (cr * 0.2126 + cg * 0.7152 + cb * 0.0722 + grade.split_balance * 0.25).clamp(0.0, 1.0)
          hi_w = smoothstep(0.15, 0.85, luma)
          sh_w = 1.0 - hi_w
          cr *= grade.shadows_tint[0] * sh_w + grade.highlights_tint[0] * hi_w
          cg *= grade.shadows_tint[1] * sh_w + grade.highlights_tint[1] * hi_w
          cb *= grade.shadows_tint[2] * sh_w + grade.highlights_tint[2] * hi_w
        end

        cr = cr.clamp(0.0, 1.0)
        cg = cg.clamp(0.0, 1.0)
        cb = cb.clamp(0.0, 1.0)

        mix_amt = grade.intensity.clamp(0.0, 1.0)
        {
          r + (cr - r) * mix_amt,
          g + (cg - g) * mix_amt,
          b + (cb - b) * mix_amt,
        }
      end

      def self.render_image(recipe : Recipe, jobs : Int32 = Parallel.default_jobs) : Luster::Image
        n = recipe.size
        cols, _rows = recipe.resolved_slice_layout
        sw = recipe.sheet_width
        sh = recipe.sheet_height

        # Display-space LUT texels are stored linearly (compress/mode=0, no double-sRGB encode)
        img = Luster::Image.new(sw, sh, Luster::ColorSpace::Linear)
        pix = img.pixels
        inv_max = 1.0 / (n - 1).to_f64
        cube = recipe.source_cube.try { |path| CubeParser.load_file(path) }
        grade = recipe.grade

        Parallel.each_index(n, jobs: jobs) do |slice_z|
          w = slice_z.to_f64 * inv_max
          tile_x = slice_z % cols
          tile_y = slice_z // cols
          base_x = tile_x * n
          base_y = tile_y * n

          n.times do |row_y|
            v = row_y.to_f64 * inv_max
            sheet_row = (base_y + row_y) * sw
            n.times do |col_x|
              u = col_x.to_f64 * inv_max
              sr, sg, sb = cube ? cube.sample_trilinear(u, v, w) : {u, v, w}
              gr, gg, gb = apply_grade(sr, sg, sb, grade)
              idx = (sheet_row + base_x + col_x) * 4
              pix[idx] = gr.clamp(0.0, 1.0).to_f32
              pix[idx + 1] = gg.clamp(0.0, 1.0).to_f32
              pix[idx + 2] = gb.clamp(0.0, 1.0).to_f32
              pix[idx + 3] = 1.0_f32
            end
          end
        end

        img
      end

      def self.bake(
        recipe : Recipe,
        output_dir : String,
        jobs : Int32 = Parallel.default_jobs,
        res_root : String? = nil,
      ) : LutResult
        started = Time.instant
        img = render_image(recipe, jobs)

        out_path = File.expand_path(recipe.output_filename, output_dir)
        Luster.write(out_path, img, format: recipe.format, bit_depth: recipe.bit_depth, lossless: true, atomic: true)

        cols, rows = recipe.resolved_slice_layout
        import_path : String? = nil
        if recipe.emit_godot_import?
          if recipe.is_3d_texture?
            import_path = Bake::GodotImport.write_3d_texture_import(
              out_path,
              cols: cols,
              rows: rows,
              vram_compress: false,
              mipmaps: false,
              res_root: res_root
            )
          else
            import_path = Bake::GodotImport.write_2d_texture_import(
              out_path,
              vram_compress: false,
              mipmaps: false,
              normal_map: false,
              res_root: res_root
            )
          end
        end

        n64 = recipe.size.to_i64
        vram_bytes = n64 * n64 * n64 * (recipe.bit_depth == 16 ? 8_i64 : 4_i64)
        elapsed_ms = (Time.instant - started).total_milliseconds.round(2)

        LutResult.new(
          name: recipe.name,
          output_path: out_path,
          import_path: import_path,
          size: recipe.size,
          layout: recipe.layout,
          sheet_dimensions: [img.width, img.height],
          slice_layout: recipe.is_3d_texture? ? [cols, rows] : nil,
          format: recipe.format.label,
          disk_bytes: File.size(out_path).to_i64,
          rgba8_vram_bytes: vram_bytes,
          elapsed_ms: elapsed_ms
        )
      end

      private def self.grade_lgg_channel(val : Float64, lift : Float64, gamma : Float64, gain : Float64) : Float64
        shifted = (val * gain + lift).clamp(0.0, 4.0)
        return shifted if (gamma - 1.0).abs < 1e-6
        safe_g = Math.max(0.1, gamma)
        shifted ** (1.0 / safe_g)
      end

      private def self.has_split_tint?(grade : GradeParams) : Bool
        sh = grade.shadows_tint
        hi = grade.highlights_tint
        (sh[0] - 1.0).abs > 1e-5 || (sh[1] - 1.0).abs > 1e-5 || (sh[2] - 1.0).abs > 1e-5 ||
          (hi[0] - 1.0).abs > 1e-5 || (hi[1] - 1.0).abs > 1e-5 || (hi[2] - 1.0).abs > 1e-5
      end

      private def self.smoothstep(edge0 : Float64, edge1 : Float64, x : Float64) : Float64
        t = ((x - edge0) / (edge1 - edge0)).clamp(0.0, 1.0)
        t * t * (3.0 - 2.0 * t)
      end
    end
  end
end
