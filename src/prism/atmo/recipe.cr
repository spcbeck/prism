require "yaml"
require "luster"

module Prism
  module Atmo
    struct Vec3
      getter x : Float64
      getter y : Float64
      getter z : Float64

      def initialize(@x : Float64, @y : Float64, @z : Float64)
      end

      def +(other : Vec3) : Vec3
        Vec3.new(@x + other.x, @y + other.y, @z + other.z)
      end

      def -(other : Vec3) : Vec3
        Vec3.new(@x - other.x, @y - other.y, @z - other.z)
      end

      def *(other : Float64) : Vec3
        Vec3.new(@x * other, @y * other, @z * other)
      end

      def *(other : Vec3) : Vec3
        Vec3.new(@x * other.x, @y * other.y, @z * other.z)
      end

      def /(other : Vec3) : Vec3
        Vec3.new(@x / other.x, @y / other.y, @z / other.z)
      end

      def exp : Vec3
        Vec3.new(::Math.exp(@x), ::Math.exp(@y), ::Math.exp(@z))
      end

      def clamp(lo : Float64, hi : Float64) : Vec3
        Vec3.new(@x.clamp(lo, hi), @y.clamp(lo, hi), @z.clamp(lo, hi))
      end

      def dot(other : Vec3) : Float64
        @x * other.x + @y * other.y + @z * other.z
      end

      def length : Float64
        ::Math.sqrt(@x * @x + @y * @y + @z * @z)
      end

      def normalize : Vec3
        len = length
        return Vec3.new(0.0, 0.0, 1.0) if len <= 1e-12
        inv = 1.0 / len
        Vec3.new(@x * inv, @y * inv, @z * inv)
      end

      def to_a : Array(Float64)
        [@x, @y, @z]
      end
    end

    class Recipe
      PRESET_NAMES = ["earthlike", "mars_dust", "titan_haze", "gas_giant"]

      getter name : String
      getter planet_radius_km : Float64
      getter atmosphere_height_km : Float64
      getter rayleigh_scattering : Vec3
      getter rayleigh_scale_height_km : Float64
      getter mie_scattering : Vec3
      getter mie_extinction : Vec3
      getter mie_scale_height_km : Float64
      getter mie_g : Float64
      getter ozone_absorption : Vec3
      getter ozone_center_km : Float64
      getter ozone_width_km : Float64
      getter ground_albedo : Vec3
      getter transmittance_size : {Int32, Int32}
      getter multiscatter_size : {Int32, Int32}
      getter format : Luster::Format
      getter? emit_gdshaderinc : Bool
      getter? emit_godot_import : Bool

      def initialize(
        @name : String = "earthlike",
        @planet_radius_km : Float64 = 6360.0,
        @atmosphere_height_km : Float64 = 100.0,
        @rayleigh_scattering : Vec3 = Vec3.new(5.802e-3, 13.558e-3, 33.1e-3),
        @rayleigh_scale_height_km : Float64 = 8.0,
        @mie_scattering : Vec3 = Vec3.new(3.996e-3, 3.996e-3, 3.996e-3),
        @mie_extinction : Vec3 = Vec3.new(4.40e-3, 4.40e-3, 4.40e-3),
        @mie_scale_height_km : Float64 = 1.2,
        @mie_g : Float64 = 0.8,
        @ozone_absorption : Vec3 = Vec3.new(0.650e-3, 1.881e-3, 0.085e-3),
        @ozone_center_km : Float64 = 25.0,
        @ozone_width_km : Float64 = 15.0,
        @ground_albedo : Vec3 = Vec3.new(0.1, 0.1, 0.1),
        @transmittance_size : {Int32, Int32} = {256, 64},
        @multiscatter_size : {Int32, Int32} = {32, 32},
        @format : Luster::Format = Luster::Format::HDR,
        @emit_gdshaderinc : Bool = true,
        @emit_godot_import : Bool = false,
      )
        raise ValidationError.new("planet_radius_km must be positive") if @planet_radius_km <= 0.0
        raise ValidationError.new("atmosphere_height_km must be positive") if @atmosphere_height_km <= 0.0
        raise ValidationError.new("rayleigh_scale_height_km must be positive") if @rayleigh_scale_height_km <= 0.0
        raise ValidationError.new("mie_scale_height_km must be positive") if @mie_scale_height_km <= 0.0
        raise ValidationError.new("ozone_width_km must be positive") if @ozone_width_km <= 0.0
        raise ValidationError.new("mie_g must be in (-1, 1)") unless @mie_g > -1.0 && @mie_g < 1.0
        if @transmittance_size[0] < 2 || @transmittance_size[1] < 2
          raise ValidationError.new("transmittance_size must be at least 2x2")
        end
        if @multiscatter_size[0] < 2 || @multiscatter_size[1] < 2
          raise ValidationError.new("multiscatter_size must be at least 2x2")
        end
        unless @format.hdr? || @format.ktx2?
          raise ValidationError.new("Atmosphere LUTs require hdr or ktx2 format (got #{@format.label})")
        end
      end

      def top_radius_km : Float64
        @planet_radius_km + @atmosphere_height_km
      end

      def self.preset(
        name : String,
        format : Luster::Format = Luster::Format::HDR,
        emit_gdshaderinc : Bool = true,
        emit_godot_import : Bool = false,
      ) : Recipe
        key = name.strip.downcase
        case key
        when "earthlike"
          new(
            name: "earthlike",
            format: format,
            emit_gdshaderinc: emit_gdshaderinc,
            emit_godot_import: emit_godot_import
          )
        when "mars_dust"
          new(
            name: "mars_dust",
            planet_radius_km: 3390.0,
            atmosphere_height_km: 80.0,
            rayleigh_scattering: Vec3.new(19.918e-3, 13.57e-3, 5.75e-3),
            rayleigh_scale_height_km: 11.1,
            mie_scattering: Vec3.new(21.0e-3, 14.2e-3, 9.5e-3),
            mie_extinction: Vec3.new(24.0e-3, 17.0e-3, 12.0e-3),
            mie_scale_height_km: 3.5,
            mie_g: 0.72,
            ozone_absorption: Vec3.new(0.0, 0.0, 0.0),
            ground_albedo: Vec3.new(0.28, 0.14, 0.08),
            format: format,
            emit_gdshaderinc: emit_gdshaderinc,
            emit_godot_import: emit_godot_import
          )
        when "titan_haze"
          new(
            name: "titan_haze",
            planet_radius_km: 2575.0,
            atmosphere_height_km: 160.0,
            rayleigh_scattering: Vec3.new(3.2e-3, 7.6e-3, 19.5e-3),
            rayleigh_scale_height_km: 20.0,
            mie_scattering: Vec3.new(28.0e-3, 18.0e-3, 6.2e-3),
            mie_extinction: Vec3.new(32.0e-3, 21.5e-3, 9.8e-3),
            mie_scale_height_km: 12.0,
            mie_g: 0.65,
            ozone_absorption: Vec3.new(0.8e-3, 1.4e-3, 3.2e-3),
            ozone_center_km: 45.0,
            ozone_width_km: 25.0,
            ground_albedo: Vec3.new(0.22, 0.16, 0.09),
            format: format,
            emit_gdshaderinc: emit_gdshaderinc,
            emit_godot_import: emit_godot_import
          )
        when "gas_giant"
          new(
            name: "gas_giant",
            planet_radius_km: 24000.0,
            atmosphere_height_km: 320.0,
            rayleigh_scattering: Vec3.new(6.8e-3, 12.4e-3, 28.5e-3),
            rayleigh_scale_height_km: 28.0,
            mie_scattering: Vec3.new(9.5e-3, 8.8e-3, 7.2e-3),
            mie_extinction: Vec3.new(11.0e-3, 10.2e-3, 8.4e-3),
            mie_scale_height_km: 14.0,
            mie_g: 0.78,
            ozone_absorption: Vec3.new(0.2e-3, 0.6e-3, 0.3e-3),
            ozone_center_km: 80.0,
            ozone_width_km: 40.0,
            ground_albedo: Vec3.new(0.35, 0.28, 0.22),
            format: format,
            emit_gdshaderinc: emit_gdshaderinc,
            emit_godot_import: emit_godot_import
          )
        else
          raise ValidationError.new("Unknown atmosphere preset '#{name}' (available: #{PRESET_NAMES.join(", ")})")
        end
      end

      def self.load_file(path : String) : Recipe
        raise ValidationError.new("Atmosphere recipe file not found: '#{path}'") unless File.file?(path)
        doc = YAML.parse(File.read(path))
        h = doc.as_h? || raise ValidationError.new("Atmosphere recipe '#{path}' must be a YAML mapping")

        base_name = File.basename(path).sub(/\.atmo\.ya?ml$/i, "").sub(/\.ya?ml$/i, "")
        base = if preset_name = h["preset"]?.try(&.as_s?)
                 preset(preset_name)
               else
                 preset("earthlike")
               end

        name = h["name"]?.try(&.as_s?) || base_name
        fmt = h["format"]?.try(&.as_s?).try { |s| Luster::Format.parse(s) } || base.format
        emit_inc = bool_opt(h["emit_gdshaderinc"]?, base.emit_gdshaderinc?)
        emit_imp = bool_opt(h["emit_godot_import"]?, base.emit_godot_import?)

        new(
          name: name,
          planet_radius_km: num_opt(h["planet_radius_km"]?, base.planet_radius_km),
          atmosphere_height_km: num_opt(h["atmosphere_height_km"]?, base.atmosphere_height_km),
          rayleigh_scattering: vec3_opt(h["rayleigh_scattering"]?, base.rayleigh_scattering),
          rayleigh_scale_height_km: num_opt(h["rayleigh_scale_height_km"]?, base.rayleigh_scale_height_km),
          mie_scattering: vec3_opt(h["mie_scattering"]?, base.mie_scattering),
          mie_extinction: vec3_opt(h["mie_extinction"]?, base.mie_extinction),
          mie_scale_height_km: num_opt(h["mie_scale_height_km"]?, base.mie_scale_height_km),
          mie_g: num_opt(h["mie_g"]?, base.mie_g),
          ozone_absorption: vec3_opt(h["ozone_absorption"]?, base.ozone_absorption),
          ozone_center_km: num_opt(h["ozone_center_km"]?, base.ozone_center_km),
          ozone_width_km: num_opt(h["ozone_width_km"]?, base.ozone_width_km),
          ground_albedo: vec3_opt(h["ground_albedo"]?, base.ground_albedo),
          transmittance_size: size2_opt(h["transmittance_size"]?, base.transmittance_size),
          multiscatter_size: size2_opt(h["multiscatter_size"]?, base.multiscatter_size),
          format: fmt,
          emit_gdshaderinc: emit_inc,
          emit_godot_import: emit_imp
        )
      rescue ex : YAML::ParseException
        raise ValidationError.new("Invalid YAML in '#{path}': #{ex.message}")
      end

      private def self.num_opt(node : YAML::Any?, default : Float64) : Float64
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

      private def self.vec3_opt(node : YAML::Any?, default : Vec3) : Vec3
        return default unless node
        arr = node.as_a? || raise ValidationError.new("Expected 3-element array for atmosphere RGB vector")
        raise ValidationError.new("Expected 3-element array for atmosphere RGB vector") unless arr.size == 3
        Vec3.new(num_opt(arr[0], default.x), num_opt(arr[1], default.y), num_opt(arr[2], default.z))
      end

      private def self.size2_opt(node : YAML::Any?, default : {Int32, Int32}) : {Int32, Int32}
        return default unless node
        arr = node.as_a? || raise ValidationError.new("Expected [W, H] size array")
        raise ValidationError.new("Expected [W, H] size array") unless arr.size == 2
        w = arr[0].as_i? || raise ValidationError.new("Invalid width integer in LUT size")
        h = arr[1].as_i? || raise ValidationError.new("Invalid height integer in LUT size")
        {w, h}
      end
    end
  end
end
