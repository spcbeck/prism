require "base64"
require "json"
require "uri"

module Prism
  module Volume
    # Pure-Crystal GLB 2.0 and glTF 2.0 triangle extractor for mesh voxelization.
    # Supports node transforms, indexed and non-indexed triangle lists, and
    # `KHR_mesh_quantization` integer `POSITION` accessors with zero C dependencies.
    module MeshLoader
      GLB_MAGIC          = 0x46546C67_u32
      GLB_CHUNK_JSON     = 0x4E4F534A_u32
      GLB_CHUNK_BIN      = 0x004E4942_u32
      COMPRESSED_EXTS    = {"EXT_meshopt_compression", "KHR_draco_mesh_compression"}
      COMP_BYTE          = 5120
      COMP_UNSIGNED_BYTE = 5121
      COMP_SHORT         = 5122
      COMP_UNSIGNED_SHRT = 5123
      COMP_UNSIGNED_INT  = 5125
      COMP_FLOAT         = 5126

      struct Vec3
        getter x : Float64
        getter y : Float64
        getter z : Float64

        def initialize(@x : Float64, @y : Float64, @z : Float64)
        end

        def -(other : Vec3) : Vec3
          Vec3.new(@x - other.x, @y - other.y, @z - other.z)
        end

        def +(other : Vec3) : Vec3
          Vec3.new(@x + other.x, @y + other.y, @z + other.z)
        end

        def cross(other : Vec3) : Vec3
          Vec3.new(
            @y * other.z - @z * other.y,
            @z * other.x - @x * other.z,
            @x * other.y - @y * other.x
          )
        end

        def dot(other : Vec3) : Float64
          @x * other.x + @y * other.y + @z * other.z
        end

        def to_a : Array(Float64)
          [@x, @y, @z]
        end
      end

      struct Triangle
        getter v0 : Vec3
        getter v1 : Vec3
        getter v2 : Vec3
        getter material : String?

        def initialize(@v0 : Vec3, @v1 : Vec3, @v2 : Vec3, @material : String? = nil)
        end
      end

      struct LoadedMesh
        getter triangles : Array(Triangle)
        getter bounds_min : Vec3
        getter bounds_max : Vec3

        def initialize(@triangles : Array(Triangle), @bounds_min : Vec3, @bounds_max : Vec3)
        end
      end

      def self.load(path : String, exclude_materials : Array(String) = [] of String) : LoadedMesh
        raise ValidationError.new("Source mesh file not found: '#{path}'") unless File.file?(path)
        ext = File.extname(path).downcase

        json_str, bin_chunk, base_dir = case ext
                                        when ".glb"
                                          read_glb(path)
                                        when ".gltf"
                                          {File.read(path), nil, File.dirname(File.expand_path(path))}
                                        else
                                          raise ValidationError.new("Unsupported mesh format '#{ext}' for '#{path}' (expected .glb or .gltf)")
                                        end

        root = begin
          JSON.parse(json_str)
        rescue ex : JSON::ParseException
          raise ValidationError.new("Invalid glTF JSON in '#{path}': #{ex.message}")
        end

        check_unsupported_compression!(root, path)
        buffers = load_buffers(root, bin_chunk, base_dir, path)
        buffer_views = root["bufferViews"]?.try(&.as_a?) || [] of JSON::Any
        accessors = root["accessors"]?.try(&.as_a?) || [] of JSON::Any
        materials = root["materials"]?.try(&.as_a?) || [] of JSON::Any
        meshes = root["meshes"]?.try(&.as_a?) || [] of JSON::Any
        nodes = root["nodes"]?.try(&.as_a?) || [] of JSON::Any

        triangles = [] of Triangle
        identity = mat4_identity

        scenes = root["scenes"]?.try(&.as_a?)
        if scenes && !scenes.empty?
          scene_idx = root["scene"]?.try(&.as_i?) || 0
          scene = scenes[scene_idx]? || scenes.first
          root_nodes = scene["nodes"]?.try(&.as_a?) || [] of JSON::Any
          root_nodes.each do |node_ref|
            if idx = node_ref.as_i?
              traverse_node(idx, identity, nodes, meshes, materials, accessors, buffer_views, buffers, exclude_materials, triangles)
            end
          end
        elsif !nodes.empty?
          referenced = Set(Int32).new
          nodes.each do |node|
            node["children"]?.try(&.as_a?).try(&.each { |child| child.as_i?.try { |child_idx| referenced << child_idx } })
          end
          nodes.each_index do |idx|
            next if referenced.includes?(idx)
            traverse_node(idx, identity, nodes, meshes, materials, accessors, buffer_views, buffers, exclude_materials, triangles)
          end
        else
          meshes.each_index do |mesh_idx|
            extract_mesh(mesh_idx, identity, meshes, materials, accessors, buffer_views, buffers, exclude_materials, triangles)
          end
        end

        if triangles.empty?
          raise BakeError.new("Mesh '#{path}' yielded zero triangles after material filtering")
        end

        min_x = Float64::INFINITY
        min_y = Float64::INFINITY
        min_z = Float64::INFINITY
        max_x = -Float64::INFINITY
        max_y = -Float64::INFINITY
        max_z = -Float64::INFINITY

        triangles.each do |tri|
          {tri.v0, tri.v1, tri.v2}.each do |v|
            min_x = v.x if v.x < min_x
            min_y = v.y if v.y < min_y
            min_z = v.z if v.z < min_z
            max_x = v.x if v.x > max_x
            max_y = v.y if v.y > max_y
            max_z = v.z if v.z > max_z
          end
        end

        LoadedMesh.new(
          triangles: triangles,
          bounds_min: Vec3.new(min_x, min_y, min_z),
          bounds_max: Vec3.new(max_x, max_y, max_z)
        )
      end

      private def self.read_glb(path : String) : {String, Bytes?, String}
        data = File.open(path, "rb", &.getb_to_end)
        raise ValidationError.new("Truncated GLB header in '#{path}'") if data.size < 12

        magic = read_u32_le(data, 0)
        version = read_u32_le(data, 4)
        raise ValidationError.new("Invalid GLB magic in '#{path}'") unless magic == GLB_MAGIC
        raise ValidationError.new("Unsupported GLB version #{version} in '#{path}' (expected 2)") unless version == 2_u32

        offset = 12
        json_str : String? = nil
        bin_chunk : Bytes? = nil

        while offset + 8 <= data.size
          chunk_len = read_u32_le(data, offset).to_i64
          chunk_type = read_u32_le(data, offset + 4)
          offset += 8
          if chunk_len < 0 || offset.to_i64 + chunk_len > data.size.to_i64
            raise ValidationError.new("Truncated GLB chunk in '#{path}'")
          end
          slice = data[offset, chunk_len.to_i32]
          if chunk_type == GLB_CHUNK_JSON && json_str.nil?
            json_str = String.new(slice)
          elsif chunk_type == GLB_CHUNK_BIN && bin_chunk.nil?
            bin_chunk = slice
          end
          offset += chunk_len.to_i32
        end

        raise ValidationError.new("GLB '#{path}' is missing a JSON chunk") unless json_text = json_str
        {json_text, bin_chunk, File.dirname(File.expand_path(path))}
      end

      private def self.check_unsupported_compression!(root : JSON::Any, path : String) : Nil
        found = [] of String
        {"extensionsRequired", "extensionsUsed"}.each do |field|
          root[field]?.try(&.as_a?).try do |arr|
            arr.each do |item|
              if ext = item.as_s?
                found << ext if COMPRESSED_EXTS.includes?(ext) && !found.includes?(ext)
              end
            end
          end
        end

        root["bufferViews"]?.try(&.as_a?).try do |bvs|
          bvs.each do |view|
            view["extensions"]?.try(&.as_h?).try do |exts|
              COMPRESSED_EXTS.each do |ext_name|
                found << ext_name if exts.has_key?(ext_name) && !found.includes?(ext_name)
              end
            end
          end
        end

        root["meshes"]?.try(&.as_a?).try do |meshes|
          meshes.each do |mesh|
            mesh["primitives"]?.try(&.as_a?).try do |prims|
              prims.each do |prim|
                prim["extensions"]?.try(&.as_h?).try do |exts|
                  COMPRESSED_EXTS.each do |ext_name|
                    found << ext_name if exts.has_key?(ext_name) && !found.includes?(ext_name)
                  end
                end
              end
            end
          end
        end

        unless found.empty?
          raise ValidationError.new("Mesh '#{path}' uses compressed geometry (#{found.join(", ")}); pass an uncompressed source or staging .glb to prism vol")
        end
      end

      private def self.load_buffers(
        root : JSON::Any,
        bin_chunk : Bytes?,
        base_dir : String,
        path : String,
      ) : Array(Bytes)
        buf_defs = root["buffers"]?.try(&.as_a?) || [] of JSON::Any
        buf_defs.map_with_index do |bdef, idx|
          if uri = bdef["uri"]?.try(&.as_s?)
            if uri.starts_with?("data:")
              comma = uri.index(',')
              raise ValidationError.new("Invalid data URI in '#{path}' buffer #{idx}") unless comma
              Base64.decode(uri[(comma + 1)..])
            else
              buf_path = File.expand_path(URI.decode(uri), base_dir)
              raise ValidationError.new("Referenced glTF buffer not found: '#{buf_path}'") unless File.file?(buf_path)
              File.open(buf_path, "rb", &.getb_to_end)
            end
          elsif idx == 0 && bin_chunk
            bin_chunk
          else
            raise ValidationError.new("glTF buffer #{idx} in '#{path}' has no URI or GLB binary chunk")
          end
        end
      end

      private def self.traverse_node(
        node_idx : Int32,
        parent_xform : StaticArray(Float64, 16),
        nodes : Array(JSON::Any),
        meshes : Array(JSON::Any),
        materials : Array(JSON::Any),
        accessors : Array(JSON::Any),
        buffer_views : Array(JSON::Any),
        buffers : Array(Bytes),
        exclude_materials : Array(String),
        out_tris : Array(Triangle),
      ) : Nil
        node = nodes[node_idx]?
        return unless node

        local_xform = node_matrix(node)
        world_xform = mat4_mul(parent_xform, local_xform)

        if mesh_idx = node["mesh"]?.try(&.as_i?)
          extract_mesh(mesh_idx, world_xform, meshes, materials, accessors, buffer_views, buffers, exclude_materials, out_tris)
        end

        node["children"]?.try(&.as_a?).try do |children|
          children.each do |child_ref|
            if cidx = child_ref.as_i?
              traverse_node(cidx, world_xform, nodes, meshes, materials, accessors, buffer_views, buffers, exclude_materials, out_tris)
            end
          end
        end
      end

      private def self.extract_mesh(
        mesh_idx : Int32,
        world_xform : StaticArray(Float64, 16),
        meshes : Array(JSON::Any),
        materials : Array(JSON::Any),
        accessors : Array(JSON::Any),
        buffer_views : Array(JSON::Any),
        buffers : Array(Bytes),
        exclude_materials : Array(String),
        out_tris : Array(Triangle),
      ) : Nil
        mesh = meshes[mesh_idx]?
        return unless mesh
        prims = mesh["primitives"]?.try(&.as_a?)
        return unless prims

        prims.each do |prim|
          mode = prim["mode"]?.try(&.as_i?) || 4
          next unless mode == 4

          mat_name = if mat_idx = prim["material"]?.try(&.as_i?)
                       materials[mat_idx]?.try(&.["name"]?.try(&.as_s?))
                     end
          next if mat_name && excluded_material?(mat_name, exclude_materials)

          pos_idx = prim["attributes"]?.try(&.["POSITION"]?.try(&.as_i?))
          next unless pos_idx

          positions = decode_positions(pos_idx, accessors, buffer_views, buffers)
          next if positions.empty?

          transformed = positions.map { |point| transform_point(world_xform, point) }

          if ind_idx = prim["indices"]?.try(&.as_i?)
            indices = decode_indices(ind_idx, accessors, buffer_views, buffers)
            i = 0
            while i + 2 < indices.size
              a = transformed[indices[i]]?
              b = transformed[indices[i + 1]]?
              c = transformed[indices[i + 2]]?
              out_tris << Triangle.new(a, b, c, mat_name) if a && b && c
              i += 3
            end
          else
            i = 0
            while i + 2 < transformed.size
              out_tris << Triangle.new(transformed[i], transformed[i + 1], transformed[i + 2], mat_name)
              i += 3
            end
          end
        end
      end

      private def self.excluded_material?(name : String, patterns : Array(String)) : Bool
        patterns.any? { |pat| File.match?(pat, name) }
      end

      private def self.decode_positions(
        acc_idx : Int32,
        accessors : Array(JSON::Any),
        buffer_views : Array(JSON::Any),
        buffers : Array(Bytes),
      ) : Array(Vec3)
        acc = accessors[acc_idx]? || raise ValidationError.new("Missing POSITION accessor #{acc_idx}")
        bv_idx = acc["bufferView"]?.try(&.as_i?) || return [] of Vec3
        bv = buffer_views[bv_idx]? || raise ValidationError.new("Missing bufferView #{bv_idx}")
        buf_idx = bv["buffer"]?.try(&.as_i?) || 0
        buf = buffers[buf_idx]? || raise ValidationError.new("Missing buffer #{buf_idx}")

        count = acc["count"]?.try(&.as_i?) || 0
        comp_type = acc["componentType"]?.try(&.as_i?) || COMP_FLOAT
        normalized = acc["normalized"]?.try(&.as_bool?) == true
        comp_size = component_byte_size(comp_type)
        default_stride = comp_size * 3
        stride = bv["byteStride"]?.try(&.as_i?) || default_stride
        base_off = (bv["byteOffset"]?.try(&.as_i?) || 0) + (acc["byteOffset"]?.try(&.as_i?) || 0)

        Array(Vec3).new(count) do |i|
          off = base_off + i * stride
          if off < 0 || off + default_stride > buf.size
            raise ValidationError.new("POSITION accessor #{acc_idx} out of buffer bounds")
          end
          Vec3.new(
            read_component(buf, off, comp_type, normalized),
            read_component(buf, off + comp_size, comp_type, normalized),
            read_component(buf, off + comp_size * 2, comp_type, normalized)
          )
        end
      end

      private def self.decode_indices(
        acc_idx : Int32,
        accessors : Array(JSON::Any),
        buffer_views : Array(JSON::Any),
        buffers : Array(Bytes),
      ) : Array(Int32)
        acc = accessors[acc_idx]? || raise ValidationError.new("Missing indices accessor #{acc_idx}")
        bv_idx = acc["bufferView"]?.try(&.as_i?) || return [] of Int32
        bv = buffer_views[bv_idx]? || raise ValidationError.new("Missing bufferView #{bv_idx}")
        buf_idx = bv["buffer"]?.try(&.as_i?) || 0
        buf = buffers[buf_idx]? || raise ValidationError.new("Missing buffer #{buf_idx}")

        count = acc["count"]?.try(&.as_i?) || 0
        comp_type = acc["componentType"]?.try(&.as_i?) || COMP_UNSIGNED_SHRT
        comp_size = component_byte_size(comp_type)
        stride = bv["byteStride"]?.try(&.as_i?) || comp_size
        base_off = (bv["byteOffset"]?.try(&.as_i?) || 0) + (acc["byteOffset"]?.try(&.as_i?) || 0)

        Array(Int32).new(count) do |i|
          off = base_off + i * stride
          if off < 0 || off + comp_size > buf.size
            raise ValidationError.new("Indices accessor #{acc_idx} out of buffer bounds")
          end
          case comp_type
          when COMP_UNSIGNED_BYTE
            buf[off].to_i32
          when COMP_UNSIGNED_SHRT
            read_u16_le(buf, off).to_i32
          when COMP_UNSIGNED_INT
            read_u32_le(buf, off).to_i32
          else
            raise ValidationError.new("Unsupported index componentType #{comp_type}")
          end
        end
      end

      private def self.component_byte_size(comp_type : Int32) : Int32
        case comp_type
        when COMP_BYTE, COMP_UNSIGNED_BYTE
          1
        when COMP_SHORT, COMP_UNSIGNED_SHRT
          2
        when COMP_UNSIGNED_INT, COMP_FLOAT
          4
        else
          raise ValidationError.new("Unsupported glTF accessor componentType #{comp_type}")
        end
      end

      private def self.read_component(buf : Bytes, off : Int32, comp_type : Int32, normalized : Bool) : Float64
        case comp_type
        when COMP_FLOAT
          read_f32_le(buf, off).to_f64
        when COMP_BYTE
          v = buf[off].to_i8!.to_f64
          normalized ? Math.max(v / 127.0, -1.0) : v
        when COMP_UNSIGNED_BYTE
          v = buf[off].to_f64
          normalized ? v / 255.0 : v
        when COMP_SHORT
          v = read_u16_le(buf, off).to_i16!.to_f64
          normalized ? Math.max(v / 32767.0, -1.0) : v
        when COMP_UNSIGNED_SHRT
          v = read_u16_le(buf, off).to_f64
          normalized ? v / 65535.0 : v
        else
          raise ValidationError.new("Unsupported POSITION componentType #{comp_type}")
        end
      end

      private def self.mat4_identity : StaticArray(Float64, 16)
        m = StaticArray(Float64, 16).new(0.0)
        m[0] = 1.0
        m[5] = 1.0
        m[10] = 1.0
        m[15] = 1.0
        m
      end

      private def self.mat4_mul(a : StaticArray(Float64, 16), b : StaticArray(Float64, 16)) : StaticArray(Float64, 16)
        out = StaticArray(Float64, 16).new(0.0)
        4.times do |col|
          4.times do |row|
            sum = 0.0
            4.times do |k|
              sum += a[k * 4 + row] * b[col * 4 + k]
            end
            out[col * 4 + row] = sum
          end
        end
        out
      end

      private def self.node_matrix(node : JSON::Any) : StaticArray(Float64, 16)
        if mat = node["matrix"]?.try(&.as_a?)
          if mat.size == 16
            m = StaticArray(Float64, 16).new(0.0)
            16.times { |i| m[i] = mat[i].as_f? || mat[i].as_i?.try(&.to_f64) || 0.0 }
            return m
          end
        end

        tx = 0.0
        ty = 0.0
        tz = 0.0
        if t = node["translation"]?.try(&.as_a?)
          tx = json_num(t[0]?, 0.0)
          ty = json_num(t[1]?, 0.0)
          tz = json_num(t[2]?, 0.0)
        end

        qx = 0.0
        qy = 0.0
        qz = 0.0
        qw = 1.0
        if r = node["rotation"]?.try(&.as_a?)
          qx = json_num(r[0]?, 0.0)
          qy = json_num(r[1]?, 0.0)
          qz = json_num(r[2]?, 0.0)
          qw = json_num(r[3]?, 1.0)
        end

        sx = 1.0
        sy = 1.0
        sz = 1.0
        if s = node["scale"]?.try(&.as_a?)
          sx = json_num(s[0]?, 1.0)
          sy = json_num(s[1]?, 1.0)
          sz = json_num(s[2]?, 1.0)
        end

        xx = qx * qx
        yy = qy * qy
        zz = qz * qz
        xy = qx * qy
        xz = qx * qz
        yz = qy * qz
        wx = qw * qx
        wy = qw * qy
        wz = qw * qz

        m = StaticArray(Float64, 16).new(0.0)
        m[0] = (1.0 - 2.0 * (yy + zz)) * sx
        m[1] = (2.0 * (xy + wz)) * sx
        m[2] = (2.0 * (xz - wy)) * sx
        m[4] = (2.0 * (xy - wz)) * sy
        m[5] = (1.0 - 2.0 * (xx + zz)) * sy
        m[6] = (2.0 * (yz + wx)) * sy
        m[8] = (2.0 * (xz + wy)) * sz
        m[9] = (2.0 * (yz - wx)) * sz
        m[10] = (1.0 - 2.0 * (xx + yy)) * sz
        m[12] = tx
        m[13] = ty
        m[14] = tz
        m[15] = 1.0
        m
      end

      private def self.transform_point(m : StaticArray(Float64, 16), p : Vec3) : Vec3
        Vec3.new(
          m[0] * p.x + m[4] * p.y + m[8] * p.z + m[12],
          m[1] * p.x + m[5] * p.y + m[9] * p.z + m[13],
          m[2] * p.x + m[6] * p.y + m[10] * p.z + m[14]
        )
      end

      private def self.json_num(node : JSON::Any?, default : Float64) : Float64
        return default unless node
        node.as_f? || node.as_i?.try(&.to_f64) || default
      end

      private def self.read_u16_le(bytes : Bytes, offset : Int32) : UInt16
        IO::ByteFormat::LittleEndian.decode(UInt16, bytes[offset, 2])
      end

      private def self.read_u32_le(bytes : Bytes, offset : Int32) : UInt32
        IO::ByteFormat::LittleEndian.decode(UInt32, bytes[offset, 4])
      end

      private def self.read_f32_le(bytes : Bytes, offset : Int32) : Float32
        IO::ByteFormat::LittleEndian.decode(Float32, bytes[offset, 4])
      end
    end
  end
end
