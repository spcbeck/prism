require "yaml"
require "luster"
require "../bake/presets"
require "../bake/recipe"

module Prism
  module Volume
    class Recipe
      MODES      = Set{"six_axis", "bent_ao"}
      WRAP_MODES = Set{"periodic", "clamp"}

      getter name : String
      getter source_volume : String?
      getter source_mesh : String?
      getter preset : String?
      getter exclude_materials : Array(String)
      getter voxel_padding : Float64
      getter shell_thickness : Int32
      getter ray_bias_voxels : Float64
      getter wrap_mode : String
      getter source_dimensions : Array(Int32)
      getter source_slice_layout : {Int32, Int32}?
      getter output_dimensions : Array(Int32)
      getter output_slice_layout : {Int32, Int32}?
      getter mode : String
      getter density_weights : {Float64, Float64, Float64, Float64}
      getter erosion_weight : Float64
      getter detail_weight : Float64
      getter density_threshold : Float64
      getter sigma_t : Float64
      getter march_steps : Int32
      getter march_distance : Float64
      getter ao_rays : Int32
      getter ao_steps : Int32
      getter ao_distance : Float64
      getter multiscatter_sigma_scale : Float64
      getter hg_forward_g : Float64
      getter hg_back_g : Float64
      getter hg_blend : Float64
      getter scatter_lut_size : {Int32, Int32}
      getter format : Luster::Format
      getter? emit_scatter_lut : Bool
      getter? emit_gdshaderinc : Bool
      getter? emit_godot_import : Bool
      getter? vram_compress : Bool

      def initialize(
        @name : String = "volume_lighting",
        @source_volume : String? = nil,
        preset : String? = nil,
        @source_mesh : String? = nil,
        @exclude_materials : Array(String) = [] of String,
        @voxel_padding : Float64 = 0.05,
        @shell_thickness : Int32 = 0,
        @ray_bias_voxels : Float64 = 1.25,
        wrap_mode : String? = nil,
        @source_dimensions : Array(Int32) = [64, 64, 64],
        @source_slice_layout : {Int32, Int32}? = nil,
        @output_dimensions : Array(Int32) = [32, 32, 32],
        @output_slice_layout : {Int32, Int32}? = nil,
        mode : String = "six_axis",
        @density_weights : {Float64, Float64, Float64, Float64} = {0.58, 0.42, 0.0, 0.0},
        @erosion_weight : Float64 = 0.24,
        @detail_weight : Float64 = 0.14,
        @density_threshold : Float64 = 0.18,
        @sigma_t : Float64 = 3.2,
        @march_steps : Int32 = 24,
        @march_distance : Float64 = 0.45,
        @ao_rays : Int32 = 26,
        @ao_steps : Int32 = 10,
        @ao_distance : Float64 = 0.28,
        @multiscatter_sigma_scale : Float64 = 0.35,
        @hg_forward_g : Float64 = 0.62,
        @hg_back_g : Float64 = -0.25,
        @hg_blend : Float64 = 0.72,
        @scatter_lut_size : {Int32, Int32} = {128, 32},
        @format : Luster::Format = Luster::Format::PNG,
        emit_scatter_lut : Bool? = nil,
        @emit_gdshaderinc : Bool = true,
        @emit_godot_import : Bool = false,
        @vram_compress : Bool = true,
      )
        @preset = preset.try(&.strip.downcase)
        source_count = (@source_volume ? 1 : 0) + (@preset ? 1 : 0) + (@source_mesh ? 1 : 0)
        if source_count == 0
          raise ValidationError.new("Volume recipe '#{@name}' must specify one of 'source_volume', 'preset', or 'source_mesh'")
        end
        if source_count > 1
          raise ValidationError.new("Volume recipe '#{@name}' must specify only one of 'source_volume', 'preset', or 'source_mesh'")
        end
        if pr = @preset
          unless Bake::Presets.exists?(pr) && Bake::Presets.default_dimensions(pr).size == 3
            raise ValidationError.new("Volume recipe '#{@name}' preset '#{pr}' is not a supported 3D preset")
          end
        end

        norm_wrap = (wrap_mode || (@source_mesh ? "clamp" : "periodic")).strip.downcase
        unless WRAP_MODES.includes?(norm_wrap)
          raise ValidationError.new("Unsupported volume wrap_mode '#{norm_wrap}' (expected one of: #{WRAP_MODES.to_a.sort!.join(", ")})")
        end
        @wrap_mode = norm_wrap

        raise ValidationError.new("voxel_padding must be >= 0") if @voxel_padding < 0.0
        raise ValidationError.new("shell_thickness must be >= 0") if @shell_thickness < 0
        raise ValidationError.new("ray_bias_voxels must be >= 0") if @ray_bias_voxels < 0.0

        @emit_scatter_lut = emit_scatter_lut.nil? ? @source_mesh.nil? : emit_scatter_lut

        norm_mode = mode.strip.downcase
        unless MODES.includes?(norm_mode)
          raise ValidationError.new("Unsupported volume lighting mode '#{mode}' (expected one of: #{MODES.to_a.sort!.join(", ")})")
        end
        @mode = norm_mode

        unless @source_dimensions.size == 3 && @source_dimensions.all? { |d| d > 0 }
          raise ValidationError.new("Volume recipe '#{@name}' source_dimensions must have 3 positive integers")
        end
        unless @output_dimensions.size == 3 && @output_dimensions.all? { |d| d > 0 }
          raise ValidationError.new("Volume recipe '#{@name}' output_dimensions must have 3 positive integers")
        end
        unless @format.png? || @format.ktx2?
          raise ValidationError.new("Volume recipe '#{@name}' format must be png or ktx2 (got #{@format.label})")
        end
        raise ValidationError.new("sigma_t must be >= 0") if @sigma_t < 0.0
        raise ValidationError.new("march_steps must be positive") if @march_steps <= 0
        raise ValidationError.new("march_distance must be positive") if @march_distance <= 0.0
        raise ValidationError.new("ao_rays must be positive") if @ao_rays <= 0
        raise ValidationError.new("ao_steps must be positive") if @ao_steps <= 0
        raise ValidationError.new("ao_distance must be positive") if @ao_distance <= 0.0
        raise ValidationError.new("multiscatter_sigma_scale must be >= 0") if @multiscatter_sigma_scale < 0.0
        raise ValidationError.new("hg_forward_g must be in (-1, 1)") unless @hg_forward_g > -1.0 && @hg_forward_g < 1.0
        raise ValidationError.new("hg_back_g must be in (-1, 1)") unless @hg_back_g > -1.0 && @hg_back_g < 1.0
        raise ValidationError.new("hg_blend must be in [0, 1]") unless @hg_blend >= 0.0 && @hg_blend <= 1.0
        if @scatter_lut_size[0] < 2 || @scatter_lut_size[1] < 2
          raise ValidationError.new("scatter_lut_size must be at least 2x2")
        end
      end

      def source_width : Int32
        @source_dimensions[0]
      end

      def source_height : Int32
        @source_dimensions[1]
      end

      def source_depth : Int32
        @source_dimensions[2]
      end

      def output_width : Int32
        @output_dimensions[0]
      end

      def output_height : Int32
        @output_dimensions[1]
      end

      def output_depth : Int32
        @output_dimensions[2]
      end

      def resolved_source_layout : {Int32, Int32}
        if layout = @source_slice_layout
          if layout[0] <= 0 || layout[1] <= 0 || layout[0] * layout[1] < source_depth
            raise ValidationError.new("Volume '#{@name}' source_slice_layout #{layout} cannot hold #{source_depth} slices")
          end
          return layout
        end
        Bake::Recipe.auto_slice_layout(source_depth)
      end

      def resolved_output_layout : {Int32, Int32}
        if layout = @output_slice_layout
          if layout[0] <= 0 || layout[1] <= 0 || layout[0] * layout[1] < output_depth
            raise ValidationError.new("Volume '#{@name}' output_slice_layout #{layout} cannot hold #{output_depth} slices")
          end
          return layout
        end
        Bake::Recipe.auto_slice_layout(output_depth)
      end

      def output_sheet_width : Int32
        output_width * resolved_output_layout[0]
      end

      def output_sheet_height : Int32
        output_height * resolved_output_layout[1]
      end

      def output_volume_filenames : Array(String)
        ext = @format.extension
        case @mode
        when "six_axis"
          ["#{@name}_occ_pos#{ext}", "#{@name}_occ_neg#{ext}"]
        when "bent_ao"
          ["#{@name}_bent_ao#{ext}"]
        else
          raise ValidationError.new("Unsupported volume mode '#{@mode}'")
        end
      end

      def scatter_lut_filename : String
        "#{@name}_scatter_lut.png"
      end

      def include_filename : String
        "#{@name}_vol.gdshaderinc"
      end

      def self.load_file(path : String) : Recipe
        raise ValidationError.new("Volume recipe file not found: '#{path}'") unless File.file?(path)
        doc = YAML.parse(File.read(path))
        h = doc.as_h? || raise ValidationError.new("Volume recipe '#{path}' must be a YAML mapping")

        default_name = File.basename(path).sub(/\.vol\.ya?ml$/i, "").sub(/\.ya?ml$/i, "")
        name = h["name"]?.try(&.as_s?) || default_name
        src_vol = h["source_volume"]?.try(&.as_s?)
        src_mesh = h["source_mesh"]?.try(&.as_s?)
        preset = h["preset"]?.try(&.as_s?)
        exclude_mats = parse_string_array(h["exclude_materials"]?, "exclude_materials in '#{name}'")
        wrap_mode = h["wrap_mode"]?.try(&.as_s?)
        emit_lut_node = h["emit_scatter_lut"]?
        emit_lut_opt = emit_lut_node ? emit_lut_node.as_bool? : nil

        out_dims = parse_dims3(h["output_dimensions"]?, [32, 32, 32], "output_dimensions in '#{name}'")
        default_src_dims = src_mesh ? out_dims.dup : [64, 64, 64]
        src_dims = parse_dims3(h["source_dimensions"]?, default_src_dims, "source_dimensions in '#{name}'")
        src_layout = parse_layout2(h["source_slice_layout"]?, "source_slice_layout in '#{name}'")
        out_layout = parse_layout2(h["output_slice_layout"]?, "output_slice_layout in '#{name}'")

        mode = h["mode"]?.try(&.as_s?) || "six_axis"
        weights = parse_vec4(h["density_weights"]?, {0.58, 0.42, 0.0, 0.0}, "density_weights in '#{name}'")
        fmt_str = h["format"]?.try(&.as_s?) || "png"
        fmt = Luster::Format.parse(fmt_str)

        Recipe.new(
          name: name,
          source_volume: src_vol,
          preset: preset,
          source_mesh: src_mesh,
          exclude_materials: exclude_mats,
          voxel_padding: parse_num(h["voxel_padding"]?, 0.05),
          shell_thickness: h["shell_thickness"]?.try(&.as_i?) || 0,
          ray_bias_voxels: parse_num(h["ray_bias_voxels"]?, 1.25),
          wrap_mode: wrap_mode,
          source_dimensions: src_dims,
          source_slice_layout: src_layout,
          output_dimensions: out_dims,
          output_slice_layout: out_layout,
          mode: mode,
          density_weights: weights,
          erosion_weight: parse_num(h["erosion_weight"]?, 0.24),
          detail_weight: parse_num(h["detail_weight"]?, 0.14),
          density_threshold: parse_num(h["density_threshold"]?, 0.18),
          sigma_t: parse_num(h["sigma_t"]?, 3.2),
          march_steps: h["march_steps"]?.try(&.as_i?) || 24,
          march_distance: parse_num(h["march_distance"]?, 0.45),
          ao_rays: h["ao_rays"]?.try(&.as_i?) || 26,
          ao_steps: h["ao_steps"]?.try(&.as_i?) || 10,
          ao_distance: parse_num(h["ao_distance"]?, 0.28),
          multiscatter_sigma_scale: parse_num(h["multiscatter_sigma_scale"]?, 0.35),
          hg_forward_g: parse_num(h["hg_forward_g"]?, 0.62),
          hg_back_g: parse_num(h["hg_back_g"]?, -0.25),
          hg_blend: parse_num(h["hg_blend"]?, 0.72),
          scatter_lut_size: parse_size2(h["scatter_lut_size"]?, {128, 32}, "scatter_lut_size in '#{name}'"),
          format: fmt,
          emit_scatter_lut: emit_lut_opt,
          emit_gdshaderinc: bool_opt(h["emit_gdshaderinc"]?, true),
          emit_godot_import: bool_opt(h["emit_godot_import"]?, false),
          vram_compress: bool_opt(h["vram_compress"]?, true)
        )
      rescue ex : YAML::ParseException
        raise ValidationError.new("Invalid YAML in '#{path}': #{ex.message}")
      end

      private def self.parse_num(node : YAML::Any?, default : Float64) : Float64
        return default unless node
        if f = node.as_f?
          f
        elsif i = node.as_i?
          i.to_f64
        else
          default
        end
      end

      private def self.bool_opt(node : YAML::Any?, default : Bool) : Bool
        return default unless node
        b = node.as_bool?
        b.nil? ? default : b
      end

      private def self.parse_string_array(node : YAML::Any?, label : String) : Array(String)
        return [] of String unless node
        arr = node.as_a? || raise ValidationError.new("#{label} must be an array of strings")
        arr.map { |item| item.as_s? || raise ValidationError.new("Invalid string entry in #{label}") }
      end

      private def self.parse_dims3(node : YAML::Any?, default : Array(Int32), label : String) : Array(Int32)
        return default unless node
        if arr = node.as_a?
          raise ValidationError.new("#{label} must have 3 elements") unless arr.size == 3
          arr.map { |v| v.as_i? || raise ValidationError.new("Invalid integer in #{label}") }
        elsif s = node.as_s?
          dims = Bake::Recipe.parse_dimensions(s)
          raise ValidationError.new("#{label} must be WxHxD") unless dims.size == 3
          dims
        else
          raise ValidationError.new("Invalid #{label}")
        end
      end

      private def self.parse_layout2(node : YAML::Any?, label : String) : {Int32, Int32}?
        return unless node
        arr = node.as_a? || raise ValidationError.new("#{label} must be [cols, rows]")
        raise ValidationError.new("#{label} must have 2 elements") unless arr.size == 2
        c = arr[0].as_i? || raise ValidationError.new("Invalid column count in #{label}")
        r = arr[1].as_i? || raise ValidationError.new("Invalid row count in #{label}")
        {c, r}
      end

      private def self.parse_size2(node : YAML::Any?, default : {Int32, Int32}, label : String) : {Int32, Int32}
        return default unless node
        arr = node.as_a? || raise ValidationError.new("#{label} must be [W, H]")
        raise ValidationError.new("#{label} must have 2 elements") unless arr.size == 2
        w = arr[0].as_i? || raise ValidationError.new("Invalid width in #{label}")
        h = arr[1].as_i? || raise ValidationError.new("Invalid height in #{label}")
        {w, h}
      end

      private def self.parse_vec4(node : YAML::Any?, default : {Float64, Float64, Float64, Float64}, label : String) : {Float64, Float64, Float64, Float64}
        return default unless node
        arr = node.as_a? || raise ValidationError.new("#{label} must be a 4-element array")
        raise ValidationError.new("#{label} must have 4 elements") unless arr.size == 4
        {
          parse_num(arr[0], default[0]),
          parse_num(arr[1], default[1]),
          parse_num(arr[2], default[2]),
          parse_num(arr[3], default[3]),
        }
      end
    end
  end
end
