require "json"

module Prism
  module Shader
    struct ShaderMetrics
      include JSON::Serializable

      getter path : String
      getter shader_type : String
      getter lines : Int32
      getter bytes : Int64
      getter render_modes : Array(String)
      getter stencil_modes : Array(String)
      getter uniforms : Int32
      getter instance_uniforms : Int32
      getter uniform_names : Array(String)
      getter global_uniform_names : Array(String)
      getter samplers : Int32
      getter sampler3d_count : Int32
      getter varyings : Int32
      getter loops : Int32
      getter max_loop_iterations : Int32
      getter max_nested_loop_product : Int32
      getter discards : Int32
      getter? uses_depth_texture : Bool
      getter? uses_screen_texture : Bool
      getter? uses_stencil : Bool
      getter? uses_depth_test_inverted : Bool
      getter? uses_hdr_output_clamp : Bool
      getter use_baked_flags : Array(String)
      getter helper_functions : Array(String)
      getter helper_fingerprints : Hash(String, String)

      def initialize(
        @path : String,
        @shader_type : String,
        @lines : Int32,
        @bytes : Int64,
        @render_modes : Array(String) = [] of String,
        @stencil_modes : Array(String) = [] of String,
        @uniforms : Int32 = 0,
        @instance_uniforms : Int32 = 0,
        @uniform_names : Array(String) = [] of String,
        @global_uniform_names : Array(String) = [] of String,
        @samplers : Int32 = 0,
        @sampler3d_count : Int32 = 0,
        @varyings : Int32 = 0,
        @loops : Int32 = 0,
        @max_loop_iterations : Int32 = 0,
        @max_nested_loop_product : Int32 = 0,
        @discards : Int32 = 0,
        @uses_depth_texture : Bool = false,
        @uses_screen_texture : Bool = false,
        @uses_stencil : Bool = false,
        @uses_depth_test_inverted : Bool = false,
        @uses_hdr_output_clamp : Bool = false,
        @use_baked_flags : Array(String) = [] of String,
        @helper_functions : Array(String) = [] of String,
        @helper_fingerprints : Hash(String, String) = {} of String => String,
      )
      end
    end
  end
end
