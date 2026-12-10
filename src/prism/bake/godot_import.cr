require "luster"

module Prism
  module Bake
    # Emits Godot 4 `.import` sidecars for 2D procedural maps, 3D slice-sheet `CompressedTexture3D`,
    # and lossless `RGBA16F`/HDR atmosphere lookup tables.
    module GodotImport
      def self.write_2d_texture_import(
        image_path : String,
        vram_compress : Bool = true,
        mipmaps : Bool = true,
        normal_map : Bool = false,
        res_root : String? = nil,
      ) : String
        import_path = "#{image_path}.import"
        source_res = to_res_path(image_path, res_root)
        compress_mode = vram_compress ? 2 : 0
        normal_val = normal_map ? 1 : 0

        content = String.build do |io|
          io << "[remap]\n\n"
          io << "importer=\"texture\"\n"
          io << "type=\"CompressedTexture2D\"\n"
          io << "metadata={\n"
          io << "\"vram_texture\": #{vram_compress ? "true" : "false"}\n"
          io << "}\n\n"
          io << "[deps]\n\n"
          io << "source_file=\"#{source_res}\"\n\n"
          io << "[params]\n\n"
          io << "compress/mode=#{compress_mode}\n"
          io << "compress/high_quality=false\n"
          io << "compress/lossy_quality=0.7\n"
          io << "compress/hdr_compression=1\n"
          io << "compress/normal_map=#{normal_val}\n"
          io << "compress/channel_pack=0\n"
          io << "mipmaps/generate=#{mipmaps ? "true" : "false"}\n"
          io << "mipmaps/limit=-1\n"
          io << "process/fix_alpha_border=false\n"
          io << "process/premult_alpha=false\n"
          io << "process/normal_map_invert_y=false\n"
          io << "process/hdr_as_srgb=false\n"
          io << "process/hdr_clamp_exposure=false\n"
          io << "process/size_limit=0\n"
          io << "detect_3d/compress_to=0\n"
        end

        Luster.atomic_write(import_path, &.print(content))
        import_path
      end

      def self.write_3d_texture_import(
        sheet_path : String,
        cols : Int32,
        rows : Int32,
        vram_compress : Bool = true,
        mipmaps : Bool = false,
        res_root : String? = nil,
      ) : String
        import_path = "#{sheet_path}.import"
        source_res = to_res_path(sheet_path, res_root)
        compress_mode = vram_compress ? 2 : 0

        content = String.build do |io|
          io << "[remap]\n\n"
          io << "importer=\"3d_texture\"\n"
          io << "type=\"CompressedTexture3D\"\n"
          io << "metadata={\n"
          io << "\"vram_texture\": #{vram_compress ? "true" : "false"}\n"
          io << "}\n\n"
          io << "[deps]\n\n"
          io << "source_file=\"#{source_res}\"\n\n"
          io << "[params]\n\n"
          io << "compress/mode=#{compress_mode}\n"
          io << "compress/high_quality=false\n"
          io << "compress/lossy_quality=0.7\n"
          io << "compress/hdr_compression=1\n"
          io << "compress/channel_pack=0\n"
          io << "mipmaps/generate=#{mipmaps ? "true" : "false"}\n"
          io << "slices/horizontal=#{cols}\n"
          io << "slices/vertical=#{rows}\n"
        end

        Luster.atomic_write(import_path, &.print(content))
        import_path
      end

      def self.write_hdr_lut_import(
        lut_path : String,
        res_root : String? = nil,
      ) : String
        write_hdr_import(lut_path, mipmaps: false, res_root: res_root)
      end

      def self.write_hdr_ibl_import(
        image_path : String,
        mipmaps : Bool = false,
        res_root : String? = nil,
      ) : String
        write_hdr_import(image_path, mipmaps: mipmaps, res_root: res_root)
      end

      private def self.write_hdr_import(
        image_path : String,
        mipmaps : Bool,
        res_root : String?,
      ) : String
        import_path = "#{image_path}.import"
        source_res = to_res_path(image_path, res_root)

        content = String.build do |io|
          io << "[remap]\n\n"
          io << "importer=\"texture\"\n"
          io << "type=\"CompressedTexture2D\"\n"
          io << "metadata={\n"
          io << "\"vram_texture\": false\n"
          io << "}\n\n"
          io << "[deps]\n\n"
          io << "source_file=\"#{source_res}\"\n\n"
          io << "[params]\n\n"
          io << "compress/mode=0\n"
          io << "compress/hdr_compression=0\n"
          io << "compress/normal_map=0\n"
          io << "mipmaps/generate=#{mipmaps ? "true" : "false"}\n"
          io << "process/hdr_as_srgb=false\n"
          io << "process/hdr_clamp_exposure=false\n"
          io << "detect_3d/compress_to=0\n"
        end

        Luster.atomic_write(import_path, &.print(content))
        import_path
      end

      private def self.to_res_path(file_path : String, res_root : String?) : String
        if root = res_root
          abs_file = File.expand_path(file_path)
          abs_root = File.expand_path(root).rstrip('/')
          if abs_file.starts_with?(abs_root + "/")
            rel = abs_file[(abs_root.size + 1)..]
            return "res://#{rel}"
          end
        end
        "res://#{File.basename(file_path)}"
      end
    end
  end
end
