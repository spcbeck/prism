require "yaml"
require "luster"
require "../bake/recipe"

module Prism
  module Lut
    struct GradeParams
      getter exposure : Float64
      getter contrast : Float64
      getter saturation : Float64
      getter temperature : Float64
      getter tint : Float64
      getter lift : {Float64, Float64, Float64}
      getter gamma : {Float64, Float64, Float64}
      getter gain : {Float64, Float64, Float64}
      getter shadows_tint : {Float64, Float64, Float64}
      getter highlights_tint : {Float64, Float64, Float64}
      getter split_balance : Float64
      getter intensity : Float64

      def initialize(
        @exposure : Float64 = 0.0,
        @contrast : Float64 = 1.0,
        @saturation : Float64 = 1.0,
        @temperature : Float64 = 0.0,
        @tint : Float64 = 0.0,
        @lift : {Float64, Float64, Float64} = {0.0, 0.0, 0.0},
        @gamma : {Float64, Float64, Float64} = {1.0, 1.0, 1.0},
        @gain : {Float64, Float64, Float64} = {1.0, 1.0, 1.0},
        @shadows_tint : {Float64, Float64, Float64} = {1.0, 1.0, 1.0},
        @highlights_tint : {Float64, Float64, Float64} = {1.0, 1.0, 1.0},
        @split_balance : Float64 = 0.0,
        @intensity : Float64 = 1.0,
      )
      end

      def self.from_yaml(h : Hash(YAML::Any, YAML::Any), base : GradeParams = GradeParams.new) : GradeParams
        new(
          exposure: parse_num(h["exposure"]?, base.exposure),
          contrast: parse_num(h["contrast"]?, base.contrast),
          saturation: parse_num(h["saturation"]?, base.saturation),
          temperature: parse_num(h["temperature"]?, base.temperature),
          tint: parse_num(h["tint"]?, base.tint),
          lift: parse_vec3(h["lift"]?, base.lift),
          gamma: parse_vec3(h["gamma"]?, base.gamma),
          gain: parse_vec3(h["gain"]?, base.gain),
          shadows_tint: parse_vec3(h["shadows_tint"]?, base.shadows_tint),
          highlights_tint: parse_vec3(h["highlights_tint"]?, base.highlights_tint),
          split_balance: parse_num(h["split_balance"]?, base.split_balance),
          intensity: parse_num(h["intensity"]?, base.intensity).clamp(0.0, 1.0)
        )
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

      private def self.parse_vec3(node : YAML::Any?, default : {Float64, Float64, Float64}) : {Float64, Float64, Float64}
        return default unless node
        if arr = node.as_a?
          {
            arr[0]?.try { |val| parse_num(val, default[0]) } || default[0],
            arr[1]?.try { |val| parse_num(val, default[1]) } || default[1],
            arr[2]?.try { |val| parse_num(val, default[2]) } || default[2],
          }
        else
          default
        end
      end
    end

    module Presets
      NAMES = [
        "neutral",
        "deep_space_cinema",
        "nebula_vibrant",
        "amber_frontier",
        "crimson_alert",
        "glacial_void",
      ]

      def self.exists?(name : String) : Bool
        NAMES.includes?(name.strip.downcase)
      end

      def self.grade_for(name : String) : GradeParams
        case name.strip.downcase
        when "neutral"
          GradeParams.new
        when "deep_space_cinema"
          GradeParams.new(
            exposure: 0.02,
            contrast: 1.06,
            saturation: 1.04,
            temperature: -0.02,
            shadows_tint: {0.95, 0.98, 1.05},
            highlights_tint: {1.03, 1.00, 0.96},
            split_balance: 0.05,
            intensity: 0.85
          )
        when "nebula_vibrant"
          GradeParams.new(
            exposure: 0.03,
            contrast: 1.07,
            saturation: 1.14,
            tint: 0.02,
            shadows_tint: {0.94, 0.95, 1.08},
            highlights_tint: {1.02, 1.04, 1.06},
            split_balance: 0.0,
            intensity: 0.88
          )
        when "amber_frontier"
          GradeParams.new(
            exposure: 0.02,
            contrast: 1.06,
            saturation: 1.06,
            temperature: 0.09,
            shadows_tint: {0.98, 0.95, 0.92},
            highlights_tint: {1.07, 1.01, 0.90},
            split_balance: 0.12,
            intensity: 0.85
          )
        when "crimson_alert"
          GradeParams.new(
            exposure: 0.02,
            contrast: 1.08,
            saturation: 1.05,
            temperature: 0.07,
            tint: 0.03,
            shadows_tint: {1.05, 0.93, 0.93},
            highlights_tint: {1.08, 0.96, 0.91},
            split_balance: -0.05,
            intensity: 0.82
          )
        when "glacial_void"
          GradeParams.new(
            exposure: 0.03,
            contrast: 1.05,
            saturation: 1.02,
            temperature: -0.09,
            tint: -0.02,
            shadows_tint: {0.92, 0.97, 1.07},
            highlights_tint: {0.96, 1.02, 1.07},
            split_balance: 0.04,
            intensity: 0.85
          )
        else
          raise ValidationError.new("Unknown LUT preset '#{name}' (available: #{NAMES.join(", ")})")
        end
      end
    end

    class Recipe
      VALID_LAYOUTS = {"3d_strip", "3d_grid", "2d_strip"}

      getter name : String
      getter preset : String?
      getter source_cube : String?
      getter size : Int32
      getter layout : String
      getter format : Luster::Format
      getter bit_depth : Int32
      getter? emit_godot_import : Bool
      getter grade : GradeParams
      getter output : String?

      def initialize(
        @name : String,
        @preset : String? = nil,
        @source_cube : String? = nil,
        @size : Int32 = 32,
        layout : String = "3d_strip",
        @format : Luster::Format = Luster::Format::PNG,
        @bit_depth : Int32 = 8,
        @emit_godot_import : Bool = false,
        @grade : GradeParams = GradeParams.new,
        @output : String? = nil,
      )
        raise ValidationError.new("LUT '#{@name}' size must be between 2 and 65 (got #{@size})") if @size < 2 || @size > 65
        norm_layout = layout.strip.downcase
        unless VALID_LAYOUTS.includes?(norm_layout)
          raise ValidationError.new("LUT '#{@name}' unsupported layout '#{layout}' (expected 3d_strip, 3d_grid, or 2d_strip)")
        end
        @layout = norm_layout
        unless @format.png?
          raise ValidationError.new("LUT '#{@name}' format must be png (got #{@format.label})")
        end
        unless @bit_depth == 8 || @bit_depth == 16
          raise ValidationError.new("LUT '#{@name}' bit_depth must be 8 or 16 (got #{@bit_depth})")
        end
      end

      def is_3d_texture? : Bool
        @layout != "2d_strip"
      end

      def resolved_slice_layout : {Int32, Int32}
        if @layout == "3d_grid"
          Bake::Recipe.auto_slice_layout(@size)
        else
          {@size, 1}
        end
      end

      def sheet_width : Int32
        cols, _ = resolved_slice_layout
        @size * cols
      end

      def sheet_height : Int32
        _, rows = resolved_slice_layout
        @size * rows
      end

      def output_filename : String
        if out_val = @output
          ext = File.extname(out_val)
          ext.empty? ? "#{out_val}#{@format.extension}" : out_val
        else
          "#{@name}#{@format.extension}"
        end
      end

      def self.preset(
        preset_name : String,
        size : Int32 = 32,
        layout : String = "3d_strip",
        bit_depth : Int32 = 8,
        emit_godot_import : Bool = false,
      ) : Recipe
        key = preset_name.strip.downcase
        new(
          name: key,
          preset: key,
          size: size,
          layout: layout,
          format: Luster::Format::PNG,
          bit_depth: bit_depth,
          emit_godot_import: emit_godot_import,
          grade: Presets.grade_for(key)
        )
      end

      def self.load_file(path : String) : Array(Recipe)
        raise ValidationError.new("LUT recipe file not found: '#{path}'") unless File.file?(path)
        if File.extname(path).downcase == ".cube"
          base_name = File.basename(path, File.extname(path))
          return [new(name: base_name, source_cube: File.expand_path(path))]
        end

        doc = YAML.parse(File.read(path))
        root = doc.as_h? || raise ValidationError.new("LUT recipe '#{path}' must be a YAML mapping")
        base_dir = File.dirname(File.expand_path(path))
        default_name = File.basename(path).sub(/\.lut\.ya?ml$/i, "").sub(/\.ya?ml$/i, "")

        if luts = root["luts"]?
          arr = luts.as_a? || raise ValidationError.new("'luts' in '#{path}' must be a sequence")
          arr.map_with_index do |entry, idx|
            h = entry.as_h? || raise ValidationError.new("LUT entry ##{idx} in '#{path}' must be a mapping")
            from_mapping(h, "#{default_name}_#{idx}", root, base_dir)
          end
        else
          [from_mapping(root, default_name, nil, base_dir)]
        end
      rescue ex : YAML::ParseException
        raise ValidationError.new("Invalid YAML in '#{path}': #{ex.message}")
      end

      private def self.from_mapping(
        h : Hash(YAML::Any, YAML::Any),
        fallback_name : String,
        defaults : Hash(YAML::Any, YAML::Any)?,
        base_dir : String,
      ) : Recipe
        preset = (h["preset"]? || defaults.try(&.["preset"]?)).try(&.as_s?).try(&.strip.downcase)
        raw_cube = (h["source_cube"]? || defaults.try(&.["source_cube"]?)).try(&.as_s?)
        resolved_cube = raw_cube.try do |cube_path|
          File.expand_path(cube_path, base_dir)
        end
        name = h["name"]?.try(&.as_s?) || preset || fallback_name

        size = (h["size"]? || defaults.try(&.["size"]?)).try(&.as_i?) || 32
        layout = (h["layout"]? || defaults.try(&.["layout"]?)).try(&.as_s?) || "3d_strip"
        fmt_str = (h["format"]? || defaults.try(&.["format"]?)).try(&.as_s?) || "png"
        fmt, bit_depth_from_fmt = resolve_format(fmt_str)
        bit_depth = (h["bit_depth"]? || defaults.try(&.["bit_depth"]?)).try(&.as_i?) || bit_depth_from_fmt || 8
        emit_import = bool_opt(h["emit_godot_import"]? || defaults.try(&.["emit_godot_import"]?), false)

        base_grade = if p = preset
                       Presets.grade_for(p)
                     else
                       GradeParams.new
                     end
        grade_node = h["grade"]? || defaults.try(&.["grade"]?)
        grade = if gmap = grade_node.try(&.as_h?)
                  GradeParams.from_yaml(gmap, base_grade)
                else
                  GradeParams.from_yaml(h, base_grade)
                end

        Recipe.new(
          name: name,
          preset: preset,
          source_cube: resolved_cube,
          size: size,
          layout: layout,
          format: fmt,
          bit_depth: bit_depth,
          emit_godot_import: emit_import,
          grade: grade,
          output: h["output"]?.try(&.as_s?)
        )
      end

      private def self.resolve_format(fmt_str : String) : {Luster::Format, Int32?}
        if fmt_str.strip.downcase == "png16"
          {Luster::Format::PNG, 16}
        else
          {Luster::Format.parse(fmt_str), nil}
        end
      end

      private def self.bool_opt(node : YAML::Any?, default : Bool) : Bool
        return default unless node
        b = node.as_bool?
        b.nil? ? default : b
      end
    end
  end
end
