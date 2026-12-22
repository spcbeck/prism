require "yaml"
require "luster"

module Prism
  module IBL
    class Recipe
      PRESET_NAMES = ["deep_space", "nebula_violet", "crimson_rift", "amber_frontier"]

      getter name : String
      getter preset : String?
      getter source_sky : String?
      getter source_width : Int32
      getter source_height : Int32
      getter irradiance_width : Int32
      getter irradiance_height : Int32
      getter radiance_width : Int32
      getter radiance_height : Int32
      getter radiance_samples : Int32
      getter radiance_roughness : Float64
      getter brdf_size : Int32
      getter brdf_samples : Int32
      getter format : Luster::Format
      getter ktx2_mode : Luster::Ktx2Mode?
      getter ktx2_quality : Int32
      getter? emit_brdf_lut : Bool
      getter? emit_gdshaderinc : Bool
      getter? emit_godot_import : Bool
      getter? emit_sky_cubemap : Bool
      getter sky_face_size : Int32
      getter? sky_mips : Bool
      getter sky_format : Luster::Format
      getter sky_ktx2_mode : Luster::Ktx2Mode?
      getter star_density_scale : Float64
      getter nebula_primary : {Float64, Float64, Float64}
      getter nebula_secondary : {Float64, Float64, Float64}
      getter nebula_intensity : Float64
      getter dust_lane_strength : Float64
      getter planet_bounce_color : {Float64, Float64, Float64}
      getter star_dir : {Float64, Float64, Float64}
      getter star_color : {Float64, Float64, Float64}
      getter star_energy : Float64
      getter sky_seed : Float64

      def initialize(
        @name : String,
        @preset : String? = "deep_space",
        @source_sky : String? = nil,
        @source_width : Int32 = 256,
        @source_height : Int32 = 128,
        @irradiance_width : Int32 = 64,
        @irradiance_height : Int32 = 32,
        @radiance_width : Int32 = 128,
        @radiance_height : Int32 = 64,
        @radiance_samples : Int32 = 48,
        @radiance_roughness : Float64 = 0.16,
        @brdf_size : Int32 = 128,
        @brdf_samples : Int32 = 64,
        @format : Luster::Format = Luster::Format::HDR,
        @ktx2_mode : Luster::Ktx2Mode? = nil,
        @ktx2_quality : Int32 = 85,
        @emit_brdf_lut : Bool = false,
        @emit_gdshaderinc : Bool = true,
        @emit_godot_import : Bool = false,
        @emit_sky_cubemap : Bool = false,
        @sky_face_size : Int32 = 1024,
        @sky_mips : Bool = true,
        @sky_format : Luster::Format = Luster::Format::KTX2,
        @sky_ktx2_mode : Luster::Ktx2Mode? = nil,
        @star_density_scale : Float64 = 1.0,
        @nebula_primary : {Float64, Float64, Float64} = {0.18, 0.30, 0.48},
        @nebula_secondary : {Float64, Float64, Float64} = {0.55, 0.30, 0.22},
        @nebula_intensity : Float64 = 0.42,
        @dust_lane_strength : Float64 = 0.45,
        @planet_bounce_color : {Float64, Float64, Float64} = {0.32, 0.62, 0.88},
        @star_dir : {Float64, Float64, Float64} = {0.55, 0.42, -0.72},
        @star_color : {Float64, Float64, Float64} = {1.0, 0.94, 0.84},
        @star_energy : Float64 = 1.6,
        @sky_seed : Float64 = 1.0,
      )
        unless @format.hdr? || @format.ktx2?
          raise ValidationError.new("IBL recipe '#{@name}' format must be hdr or ktx2 (got #{@format.label})")
        end
        if km = @ktx2_mode
          unless @format.ktx2?
            raise ValidationError.new("IBL recipe '#{@name}' ktx2_mode '#{km.label}' requires format: ktx2 (got #{@format.label})")
          end
          unless km.hdr?
            raise ValidationError.new("IBL recipe '#{@name}' ktx2_mode must be uastc_hdr_4x4 or uastc_hdr_6x6i (got '#{km.label}')")
          end
        end
        if @ktx2_quality < 1 || @ktx2_quality > 100
          raise ValidationError.new("IBL recipe '#{@name}' ktx2_quality must be in 1..100 (got #{@ktx2_quality})")
        end
        unless @sky_format.gpu_container?
          raise ValidationError.new("IBL recipe '#{@name}' sky_format must be ktx2 or dds (got #{@sky_format.label})")
        end
        if skm = @sky_ktx2_mode
          unless @sky_format.ktx2?
            raise ValidationError.new("IBL recipe '#{@name}' sky_ktx2_mode '#{skm.label}' requires sky_format: ktx2 (got #{@sky_format.label})")
          end
          unless skm.hdr?
            raise ValidationError.new("IBL recipe '#{@name}' sky_ktx2_mode must be uastc_hdr_4x4 or uastc_hdr_6x6i (got '#{skm.label}')")
          end
        end
        if @star_density_scale < 0.0
          raise ValidationError.new("IBL recipe '#{@name}' star_density_scale must be >= 0 (got #{@star_density_scale})")
        end
        validate_positive(@source_width, "source_width")
        validate_positive(@source_height, "source_height")
        validate_positive(@irradiance_width, "irradiance_width")
        validate_positive(@irradiance_height, "irradiance_height")
        validate_positive(@radiance_width, "radiance_width")
        validate_positive(@radiance_height, "radiance_height")
        validate_positive(@radiance_samples, "radiance_samples")
        validate_positive(@brdf_size, "brdf_size")
        validate_positive(@brdf_samples, "brdf_samples")
        validate_positive(@sky_face_size, "sky_face_size")
      end

      def irradiance_filename : String
        "#{@name}_irradiance#{@format.extension}"
      end

      def radiance_filename : String
        "#{@name}_radiance#{@format.extension}"
      end

      def brdf_lut_filename : String
        "#{@name}_brdf_lut.png"
      end

      def include_filename : String
        "#{@name}_ibl.gdshaderinc"
      end

      def sky_filename : String
        "#{@name}_sky#{@sky_format.extension}"
      end

      def self.preset(
        preset_name : String,
        format : Luster::Format = Luster::Format::HDR,
        emit_brdf_lut : Bool = false,
        emit_gdshaderinc : Bool = true,
        emit_godot_import : Bool = false,
        ktx2_mode : Luster::Ktx2Mode? = nil,
        ktx2_quality : Int32 = 85,
        emit_sky_cubemap : Bool = false,
        sky_face_size : Int32 = 1024,
        sky_mips : Bool = true,
        sky_format : Luster::Format = Luster::Format::KTX2,
        sky_ktx2_mode : Luster::Ktx2Mode? = nil,
        star_density_scale : Float64 = 1.0,
      ) : Recipe
        key = preset_name.strip.downcase
        defaults = preset_defaults(key)
        new(
          name: key,
          preset: key,
          format: format,
          ktx2_mode: ktx2_mode,
          ktx2_quality: ktx2_quality,
          emit_brdf_lut: emit_brdf_lut,
          emit_gdshaderinc: emit_gdshaderinc,
          emit_godot_import: emit_godot_import,
          emit_sky_cubemap: emit_sky_cubemap,
          sky_face_size: sky_face_size,
          sky_mips: sky_mips,
          sky_format: sky_format,
          sky_ktx2_mode: sky_ktx2_mode,
          star_density_scale: star_density_scale,
          nebula_primary: defaults[:nebula_primary],
          nebula_secondary: defaults[:nebula_secondary],
          nebula_intensity: defaults[:nebula_intensity],
          dust_lane_strength: defaults[:dust_lane_strength],
          planet_bounce_color: defaults[:planet_bounce_color],
          star_color: defaults[:star_color],
          star_energy: defaults[:star_energy],
          sky_seed: defaults[:sky_seed]
        )
      end

      def self.load_file(path : String) : Recipe
        raise ValidationError.new("IBL recipe file not found: '#{path}'") unless File.file?(path)
        doc = YAML.parse(File.read(path))
        root = doc.as_h? || raise ValidationError.new("IBL recipe '#{path}' must be a YAML mapping")

        default_name = File.basename(path).sub(/\.ibl\.ya?ml$/i, "").sub(/\.ya?ml$/i, "")
        preset = root["preset"]?.try(&.as_s?).try(&.strip.downcase)
        name = root["name"]?.try(&.as_s?) || preset || default_name
        source_sky = root["source_sky"]?.try(&.as_s?)
        defaults = preset ? preset_defaults(preset) : preset_defaults("deep_space")

        src_sz = parse_size_pair(root["source_size"]?, {256, 128}, "source_size")
        irr_sz = parse_size_pair(root["irradiance_size"]?, {64, 32}, "irradiance_size")
        rad_sz = parse_size_pair(root["radiance_size"]?, {128, 64}, "radiance_size")
        fmt_str = root["format"]?.try(&.as_s?) || "hdr"
        ktx2_mode = root["ktx2_mode"]?.try(&.as_s?).try { |mode_str| Luster::Ktx2Mode.parse(mode_str) }
        ktx2_quality = root["ktx2_quality"]?.try(&.as_i?) || 85
        sky_fmt_str = root["sky_format"]?.try(&.as_s?) || "ktx2"
        sky_ktx2_mode = root["sky_ktx2_mode"]?.try(&.as_s?).try { |mode_str| Luster::Ktx2Mode.parse(mode_str) }

        new(
          name: name,
          preset: source_sky ? nil : (preset || "deep_space"),
          source_sky: source_sky,
          source_width: src_sz[0],
          source_height: src_sz[1],
          irradiance_width: irr_sz[0],
          irradiance_height: irr_sz[1],
          radiance_width: rad_sz[0],
          radiance_height: rad_sz[1],
          radiance_samples: root["radiance_samples"]?.try(&.as_i?) || 48,
          radiance_roughness: parse_num(root["radiance_roughness"]?, 0.16).clamp(0.02, 0.95),
          brdf_size: root["brdf_size"]?.try(&.as_i?) || 128,
          brdf_samples: root["brdf_samples"]?.try(&.as_i?) || 64,
          format: Luster::Format.parse(fmt_str),
          ktx2_mode: ktx2_mode,
          ktx2_quality: ktx2_quality,
          emit_brdf_lut: bool_opt(root["emit_brdf_lut"]?, false),
          emit_gdshaderinc: bool_opt(root["emit_gdshaderinc"]?, true),
          emit_godot_import: bool_opt(root["emit_godot_import"]?, false),
          emit_sky_cubemap: bool_opt(root["emit_sky_cubemap"]?, false),
          sky_face_size: root["sky_face_size"]?.try(&.as_i?) || 1024,
          sky_mips: bool_opt(root["sky_mips"]?, true),
          sky_format: Luster::Format.parse(sky_fmt_str),
          sky_ktx2_mode: sky_ktx2_mode,
          star_density_scale: parse_num(root["star_density_scale"]?, 1.0),
          nebula_primary: parse_vec3(root["nebula_primary"]?, defaults[:nebula_primary]),
          nebula_secondary: parse_vec3(root["nebula_secondary"]?, defaults[:nebula_secondary]),
          nebula_intensity: parse_num(root["nebula_intensity"]?, defaults[:nebula_intensity]),
          dust_lane_strength: parse_num(root["dust_lane_strength"]?, defaults[:dust_lane_strength]),
          planet_bounce_color: parse_vec3(root["planet_bounce_color"]?, defaults[:planet_bounce_color]),
          star_dir: parse_vec3(root["star_dir"]?, {0.55, 0.42, -0.72}),
          star_color: parse_vec3(root["star_color"]?, defaults[:star_color]),
          star_energy: parse_num(root["star_energy"]?, defaults[:star_energy]),
          sky_seed: parse_num(root["sky_seed"]?, defaults[:sky_seed])
        )
      rescue ex : YAML::ParseException
        raise ValidationError.new("Invalid YAML in '#{path}': #{ex.message}")
      end

      private def validate_positive(val : Int32, field : String) : Nil
        raise ValidationError.new("IBL '#{@name}' #{field} must be positive (got #{val})") if val <= 0
      end

      private def self.preset_defaults(name : String)
        case name
        when "deep_space"
          {
            nebula_primary:      {0.18, 0.30, 0.48},
            nebula_secondary:    {0.55, 0.30, 0.22},
            nebula_intensity:    0.40,
            dust_lane_strength:  0.45,
            planet_bounce_color: {0.32, 0.62, 0.88},
            star_color:          {1.0, 0.94, 0.84},
            star_energy:         1.6,
            sky_seed:            1.0,
          }
        when "nebula_violet"
          {
            nebula_primary:      {0.28, 0.14, 0.54},
            nebula_secondary:    {0.18, 0.72, 0.86},
            nebula_intensity:    0.76,
            dust_lane_strength:  0.56,
            planet_bounce_color: {0.34, 0.66, 0.92},
            star_color:          {0.92, 0.96, 1.0},
            star_energy:         1.5,
            sky_seed:            3.7,
          }
        when "crimson_rift"
          {
            nebula_primary:      {0.52, 0.14, 0.18},
            nebula_secondary:    {0.88, 0.46, 0.20},
            nebula_intensity:    0.72,
            dust_lane_strength:  0.58,
            planet_bounce_color: {0.68, 0.30, 0.24},
            star_color:          {1.0, 0.82, 0.66},
            star_energy:         1.7,
            sky_seed:            7.3,
          }
        when "amber_frontier"
          {
            nebula_primary:      {0.36, 0.25, 0.16},
            nebula_secondary:    {0.82, 0.56, 0.24},
            nebula_intensity:    0.58,
            dust_lane_strength:  0.50,
            planet_bounce_color: {0.58, 0.48, 0.34},
            star_color:          {1.0, 0.90, 0.74},
            star_energy:         1.65,
            sky_seed:            5.1,
          }
        else
          raise ValidationError.new("Unknown IBL preset '#{name}' (available: #{PRESET_NAMES.join(", ")})")
        end
      end

      private def self.parse_size_pair(node : YAML::Any?, default : {Int32, Int32}, field : String) : {Int32, Int32}
        return default unless node
        arr = node.as_a? || raise ValidationError.new("IBL '#{field}' must be [W, H]")
        raise ValidationError.new("IBL '#{field}' must have 2 elements") unless arr.size == 2
        w = arr[0].as_i? || raise ValidationError.new("Invalid width in '#{field}'")
        h = arr[1].as_i? || raise ValidationError.new("Invalid height in '#{field}'")
        {w, h}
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

      private def self.bool_opt(node : YAML::Any?, default : Bool) : Bool
        return default unless node
        b = node.as_bool?
        b.nil? ? default : b
      end
    end
  end
end
