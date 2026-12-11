require "yaml"
require "luster"

module Prism
  module Bake
    struct ChannelSpec
      SUPPORTED_GENERATORS = Set{
        "perlin2",
        "gnoise2",
        "worley2",
        "worley2_edge",
        "ridged2",
        "value3",
        "perlin3",
        "worley3",
        "curl3_x",
        "curl3_y",
        "curl3_z",
        "curl3_mag",
        "fbm_curl3_x",
        "fbm_curl3_y",
        "fbm_curl3_z",
        "fbm_curl3_mag",
        "constant",
      }

      getter generator : String
      getter period : Float64
      getter period_y : Float64?
      getter octaves : Int32
      getter offset : {Float64, Float64, Float64}
      getter power : Float64
      getter? invert : Bool
      getter scale : Float64
      getter bias : Float64
      getter value : Float64

      def initialize(
        generator : String,
        @period : Float64 = 4.0,
        @period_y : Float64? = nil,
        @octaves : Int32 = 4,
        @offset : {Float64, Float64, Float64} = {0.0, 0.0, 0.0},
        @power : Float64 = 1.0,
        @invert : Bool = false,
        @scale : Float64 = 1.0,
        @bias : Float64 = 0.0,
        @value : Float64 = 1.0,
      )
        norm = generator.strip.downcase
        unless SUPPORTED_GENERATORS.includes?(norm)
          raise ValidationError.new("Unsupported channel generator '#{generator}' (expected one of: #{SUPPORTED_GENERATORS.to_a.sort!.join(", ")})")
        end
        @generator = norm
      end

      def self.from_yaml(node : YAML::Any, channel_name : String) : ChannelSpec
        h = node.as_h? || raise ValidationError.new("Channel '#{channel_name}' must be a mapping")
        gen = h["generator"]?.try(&.as_s?) || raise ValidationError.new("Channel '#{channel_name}' requires 'generator'")
        period = parse_num(h["period"]?, 4.0)
        period_y = h["period_y"]? ? parse_num(h["period_y"]?, period) : nil
        octaves = h["octaves"]?.try(&.as_i?) || 4
        raise ValidationError.new("Channel '#{channel_name}' octaves must be positive") if octaves <= 0

        offset = {0.0, 0.0, 0.0}
        if off = h["offset"]?
          if arr = off.as_a?
            ox = arr[0]?.try { |v| parse_num(v, 0.0) } || 0.0
            oy = arr[1]?.try { |v| parse_num(v, 0.0) } || 0.0
            oz = arr[2]?.try { |v| parse_num(v, 0.0) } || 0.0
            offset = {ox, oy, oz}
          end
        end

        power = parse_num(h["power"]?, 1.0)
        invert = h["invert"]?.try(&.as_bool?) == true
        scale = parse_num(h["scale"]?, 1.0)
        bias = parse_num(h["bias"]?, 0.0)
        value = parse_num(h["value"]?, 1.0)

        new(
          generator: gen.strip.downcase,
          period: period,
          period_y: period_y,
          octaves: octaves,
          offset: offset,
          power: power,
          invert: invert,
          scale: scale,
          bias: bias,
          value: value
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
    end

    class Recipe
      getter name : String
      getter preset : String?
      getter dimensions : Array(Int32)
      getter format : Luster::Format
      getter bit_depth : Int32
      getter slice_layout : {Int32, Int32}?
      getter? emit_godot_import : Bool
      getter? vram_compress : Bool
      getter? mipmaps : Bool
      getter? normal_map : Bool
      getter channels : Hash(String, ChannelSpec)?
      getter output : String?

      def initialize(
        @name : String,
        @preset : String? = nil,
        @dimensions : Array(Int32) = [512, 512],
        @format : Luster::Format = Luster::Format::PNG,
        @bit_depth : Int32 = 8,
        @slice_layout : {Int32, Int32}? = nil,
        @emit_godot_import : Bool = false,
        @vram_compress : Bool = true,
        mipmaps : Bool? = nil,
        @channels : Hash(String, ChannelSpec)? = nil,
        @output : String? = nil,
        @normal_map : Bool = false,
      )
        unless @dimensions.size == 2 || @dimensions.size == 3
          raise ValidationError.new("Recipe '#{@name}' dimensions must have 2 or 3 entries (got #{@dimensions.inspect})")
        end
        if @dimensions.any? { |d| d <= 0 }
          raise ValidationError.new("Recipe '#{@name}' dimensions must all be positive (got #{@dimensions.inspect})")
        end
        unless @bit_depth == 8 || @bit_depth == 16
          raise ValidationError.new("Recipe '#{@name}' bit_depth must be 8 or 16 (got #{@bit_depth})")
        end
        if @bit_depth == 16 && !@format.png?
          raise ValidationError.new("Recipe '#{@name}' bit_depth 16 is only valid for PNG format")
        end
        if @preset.nil? && @channels.nil?
          raise ValidationError.new("Recipe '#{@name}' must specify either 'preset' or 'channels'")
        end
        @mipmaps = mipmaps.nil? ? (@dimensions.size == 2) : mipmaps
      end

      def is_3d? : Bool
        @dimensions.size == 3
      end

      def width : Int32
        @dimensions[0]
      end

      def height : Int32
        @dimensions[1]
      end

      def depth : Int32
        is_3d? ? @dimensions[2] : 1
      end

      def resolved_slice_layout : {Int32, Int32}
        return {1, 1} unless is_3d?
        if layout = @slice_layout
          if layout[0] <= 0 || layout[1] <= 0 || layout[0] * layout[1] < depth
            raise ValidationError.new("Recipe '#{@name}' slice_layout #{layout} cannot hold #{depth} depth slices")
          end
          return layout
        end
        self.class.auto_slice_layout(depth)
      end

      def sheet_width : Int32
        is_3d? ? width * resolved_slice_layout[0] : width
      end

      def sheet_height : Int32
        is_3d? ? height * resolved_slice_layout[1] : height
      end

      def output_filename : String
        if out_val = @output
          ext = File.extname(out_val)
          ext.empty? ? "#{out_val}#{@format.extension}" : out_val
        else
          "#{@name}#{@format.extension}"
        end
      end

      def self.auto_slice_layout(depth : Int32) : {Int32, Int32}
        return {1, 1} if depth <= 1
        if (depth & (depth - 1)) == 0
          bits = 0
          tmp = depth
          while tmp > 1
            tmp >>= 1
            bits += 1
          end
          cols = 1 << ((bits + 1) // 2)
          rows = depth // cols
          return {cols, rows}
        end
        cols = ::Math.sqrt(depth.to_f64).ceil.to_i32
        rows = (depth + cols - 1) // cols
        {cols, rows}
      end

      def self.parse_dimensions(str : String) : Array(Int32)
        parts = str.downcase.split('x', remove_empty: true)
        unless parts.size == 2 || parts.size == 3
          raise ValidationError.new("Invalid size '#{str}' (expected WxH or WxHxD)")
        end
        parts.map do |part|
          val = part.strip.to_i32? || raise ValidationError.new("Invalid integer dimension '#{part}' in '#{str}'")
          raise ValidationError.new("Dimension must be positive in '#{str}'") if val <= 0
          val
        end
      end

      def self.load_file(path : String) : Array(Recipe)
        raise ValidationError.new("Bake recipe file not found: '#{path}'") unless File.file?(path)
        doc = YAML.parse(File.read(path))
        root = doc.as_h? || raise ValidationError.new("Bake recipe '#{path}' must be a YAML mapping")

        default_name = File.basename(path).sub(/\.prism\.ya?ml$/i, "").sub(/\.ya?ml$/i, "")
        if textures = root["textures"]?
          arr = textures.as_a? || raise ValidationError.new("'textures' in '#{path}' must be a sequence")
          arr.map_with_index do |entry, idx|
            h = entry.as_h? || raise ValidationError.new("Texture entry ##{idx} in '#{path}' must be a mapping")
            from_mapping(h, "#{default_name}_#{idx}", root)
          end
        else
          [from_mapping(root, default_name, nil)]
        end
      rescue ex : YAML::ParseException
        raise ValidationError.new("Invalid YAML in '#{path}': #{ex.message}")
      end

      private def self.from_mapping(
        h : Hash(YAML::Any, YAML::Any),
        fallback_name : String,
        defaults : Hash(YAML::Any, YAML::Any)?,
      ) : Recipe
        preset = (h["preset"]? || defaults.try(&.["preset"]?)).try(&.as_s?).try(&.strip.downcase)
        name = h["name"]?.try(&.as_s?) || preset || fallback_name

        dims_node = h["dimensions"]? || h["size"]?
        dims = if dims_node
                 if arr = dims_node.as_a?
                   arr.map { |v| v.as_i? || raise ValidationError.new("Invalid dimension in '#{name}'") }
                 elsif s = dims_node.as_s?
                   parse_dimensions(s)
                 else
                   raise ValidationError.new("Invalid dimensions in '#{name}'")
                 end
               elsif preset && Presets.exists?(preset)
                 Presets.default_dimensions(preset)
               else
                 [512, 512]
               end

        fmt_node = h["format"]? || defaults.try(&.["format"]?)
        fmt_str = fmt_node.try(&.as_s?) || "png"
        fmt = Luster::Format.parse(fmt_str)

        bit_depth = (h["bit_depth"]? || defaults.try(&.["bit_depth"]?)).try(&.as_i?) || 8

        layout : {Int32, Int32}? = nil
        if lnode = h["slice_layout"]?
          if arr = lnode.as_a?
            raise ValidationError.new("slice_layout in '#{name}' must have 2 elements") unless arr.size == 2
            c = arr[0].as_i? || raise ValidationError.new("Invalid slice_layout column count in '#{name}'")
            r = arr[1].as_i? || raise ValidationError.new("Invalid slice_layout row count in '#{name}'")
            layout = {c, r}
          end
        end

        is_stbn = preset == "stbn"
        emit_import = bool_opt(h["emit_godot_import"]? || defaults.try(&.["emit_godot_import"]?), false)
        vram_compress = bool_opt(h["vram_compress"]? || defaults.try(&.["vram_compress"]?), !is_stbn)
        normal_map = bool_opt(h["normal_map"]? || defaults.try(&.["normal_map"]?), false)
        mipmaps : Bool? = is_stbn ? false : nil
        if mnode = (h["mipmaps"]? || defaults.try(&.["mipmaps"]?))
          mipmaps = mnode.as_bool?
        end

        channels : Hash(String, ChannelSpec)? = nil
        if cnode = h["channels"]?
          cmap = cnode.as_h? || raise ValidationError.new("'channels' in '#{name}' must be a mapping")
          parsed = {} of String => ChannelSpec
          cmap.each do |k, v|
            key = (k.as_s? || k.to_s).strip.downcase
            unless {"r", "g", "b", "a"}.includes?(key)
              raise ValidationError.new("Unsupported channel '#{key}' in '#{name}' (expected r, g, b, or a)")
            end
            parsed[key] = ChannelSpec.from_yaml(v, key)
          end
          channels = parsed
        end

        output = h["output"]?.try(&.as_s?)

        Recipe.new(
          name: name,
          preset: preset,
          dimensions: dims,
          format: fmt,
          bit_depth: bit_depth,
          slice_layout: layout,
          emit_godot_import: emit_import,
          vram_compress: vram_compress,
          mipmaps: mipmaps,
          channels: channels,
          output: output,
          normal_map: normal_map
        )
      end

      private def self.bool_opt(node : YAML::Any?, default : Bool) : Bool
        return default unless node
        b = node.as_bool?
        b.nil? ? default : b
      end
    end
  end
end
