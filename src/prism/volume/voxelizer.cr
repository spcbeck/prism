require "./mesh_loader"

module Prism
  module Volume
    # Conservative surface-shell triangle voxelizer using Akenine-Moeller
    # triangle-AABB Separating Axis Theorem (SAT) overlap tests.
    module Voxelizer
      def self.voxelize(
        mesh : MeshLoader::LoadedMesh,
        width : Int32,
        height : Int32,
        depth : Int32,
        padding : Float64 = 0.05,
        shell_thickness : Int32 = 0,
      ) : {Slice(Float32), MeshLoader::Vec3, MeshLoader::Vec3}
        min_b = mesh.bounds_min
        max_b = mesh.bounds_max
        ext_x = max_b.x - min_b.x
        ext_y = max_b.y - min_b.y
        ext_z = max_b.z - min_b.z
        max_ext = Math.max(ext_x, Math.max(ext_y, ext_z))
        max_ext = 1.0 if max_ext < 1e-6

        min_dim = Math.min(width, Math.min(height, depth))
        pad = Math.max(max_ext * padding, 1.15 * max_ext / Math.max(1, min_dim - 2).to_f64)

        padded_min = MeshLoader::Vec3.new(min_b.x - pad, min_b.y - pad, min_b.z - pad)
        padded_max = MeshLoader::Vec3.new(max_b.x + pad, max_b.y + pad, max_b.z + pad)

        size_x = padded_max.x - padded_min.x
        size_y = padded_max.y - padded_min.y
        size_z = padded_max.z - padded_min.z
        dx = size_x / width.to_f64
        dy = size_y / height.to_f64
        dz = size_z / depth.to_f64
        hx = dx * 0.5
        hy = dy * 0.5
        hz = dz * 0.5

        inv_dx = 1.0 / dx
        inv_dy = 1.0 / dy
        inv_dz = 1.0 / dz

        grid = Slice(Float32).new(width * height * depth, 0.0_f32)
        stride_z = width * height

        mesh.triangles.each do |tri|
          t_min_x = Math.min(tri.v0.x, Math.min(tri.v1.x, tri.v2.x))
          t_max_x = Math.max(tri.v0.x, Math.max(tri.v1.x, tri.v2.x))
          t_min_y = Math.min(tri.v0.y, Math.min(tri.v1.y, tri.v2.y))
          t_max_y = Math.max(tri.v0.y, Math.max(tri.v1.y, tri.v2.y))
          t_min_z = Math.min(tri.v0.z, Math.min(tri.v1.z, tri.v2.z))
          t_max_z = Math.max(tri.v0.z, Math.max(tri.v1.z, tri.v2.z))

          ix0 = ((t_min_x - padded_min.x) * inv_dx).floor.to_i32.clamp(0, width - 1)
          ix1 = ((t_max_x - padded_min.x) * inv_dx).floor.to_i32.clamp(0, width - 1)
          iy0 = ((t_min_y - padded_min.y) * inv_dy).floor.to_i32.clamp(0, height - 1)
          iy1 = ((t_max_y - padded_min.y) * inv_dy).floor.to_i32.clamp(0, height - 1)
          iz0 = ((t_min_z - padded_min.z) * inv_dz).floor.to_i32.clamp(0, depth - 1)
          iz1 = ((t_max_z - padded_min.z) * inv_dz).floor.to_i32.clamp(0, depth - 1)

          (iz0..iz1).each do |z|
            cz = padded_min.z + (z.to_f64 + 0.5) * dz
            z_off = z * stride_z
            (iy0..iy1).each do |y|
              cy = padded_min.y + (y.to_f64 + 0.5) * dy
              row_off = z_off + y * width
              (ix0..ix1).each do |x|
                idx = row_off + x
                next if grid[idx] >= 1.0_f32
                cx = padded_min.x + (x.to_f64 + 0.5) * dx
                if tri_box_overlap?(cx, cy, cz, hx, hy, hz, tri.v0, tri.v1, tri.v2)
                  grid[idx] = 1.0_f32
                end
              end
            end
          end
        end

        if shell_thickness > 0
          grid = dilate(grid, width, height, depth, shell_thickness)
        end

        {grid, padded_min, padded_max}
      end

      def self.tri_box_overlap?(
        cx : Float64,
        cy : Float64,
        cz : Float64,
        hx : Float64,
        hy : Float64,
        hz : Float64,
        a : MeshLoader::Vec3,
        b : MeshLoader::Vec3,
        c : MeshLoader::Vec3,
      ) : Bool
        v0x = a.x - cx
        v0y = a.y - cy
        v0z = a.z - cz
        v1x = b.x - cx
        v1y = b.y - cy
        v1z = b.z - cz
        v2x = c.x - cx
        v2y = c.y - cy
        v2z = c.z - cz

        # 3 AABB face normals
        return false if Math.min(v0x, Math.min(v1x, v2x)) > hx || Math.max(v0x, Math.max(v1x, v2x)) < -hx
        return false if Math.min(v0y, Math.min(v1y, v2y)) > hy || Math.max(v0y, Math.max(v1y, v2y)) < -hy
        return false if Math.min(v0z, Math.min(v1z, v2z)) > hz || Math.max(v0z, Math.max(v1z, v2z)) < -hz

        e0x = v1x - v0x
        e0y = v1y - v0y
        e0z = v1z - v0z
        e1x = v2x - v1x
        e1y = v2y - v1y
        e1z = v2z - v1z
        e2x = v0x - v2x
        e2y = v0y - v2y
        e2z = v0z - v2z

        # 9 edge x axis cross-product separating axes
        return false unless axis_test_x(e0z, e0y, v0y, v0z, v2y, v2z, hy, hz)
        return false unless axis_test_y(e0z, e0x, v0x, v0z, v2x, v2z, hx, hz)
        return false unless axis_test_z(e0y, e0x, v1x, v1y, v2x, v2y, hx, hy)

        return false unless axis_test_x(e1z, e1y, v0y, v0z, v2y, v2z, hy, hz)
        return false unless axis_test_y(e1z, e1x, v0x, v0z, v2x, v2z, hx, hz)
        return false unless axis_test_z(e1y, e1x, v0x, v0y, v1x, v1y, hx, hy)

        return false unless axis_test_x(e2z, e2y, v0y, v0z, v1y, v1z, hy, hz)
        return false unless axis_test_y(e2z, e2x, v0x, v0z, v1x, v1z, hx, hz)
        return false unless axis_test_z(e2y, e2x, v1x, v1y, v2x, v2y, hx, hy)

        # Triangle normal vs AABB
        nx = e0y * e1z - e0z * e1y
        ny = e0z * e1x - e0x * e1z
        nz = e0x * e1y - e0y * e1x
        plane_box_overlap?(nx, ny, nz, v0x, v0y, v0z, hx, hy, hz)
      end

      private def self.axis_test_x(a : Float64, b : Float64, v0y : Float64, v0z : Float64, v2y : Float64, v2z : Float64, hy : Float64, hz : Float64) : Bool
        p0 = a * v0y - b * v0z
        p2 = a * v2y - b * v2z
        min_p = Math.min(p0, p2)
        max_p = Math.max(p0, p2)
        rad = a.abs * hy + b.abs * hz
        !(min_p > rad || max_p < -rad)
      end

      private def self.axis_test_y(a : Float64, b : Float64, v0x : Float64, v0z : Float64, v2x : Float64, v2z : Float64, hx : Float64, hz : Float64) : Bool
        p0 = -a * v0x + b * v0z
        p2 = -a * v2x + b * v2z
        min_p = Math.min(p0, p2)
        max_p = Math.max(p0, p2)
        rad = a.abs * hx + b.abs * hz
        !(min_p > rad || max_p < -rad)
      end

      private def self.axis_test_z(a : Float64, b : Float64, v0x : Float64, v0y : Float64, v1x : Float64, v1y : Float64, hx : Float64, hy : Float64) : Bool
        p0 = a * v0x - b * v0y
        p1 = a * v1x - b * v1y
        min_p = Math.min(p0, p1)
        max_p = Math.max(p0, p1)
        rad = a.abs * hx + b.abs * hy
        !(min_p > rad || max_p < -rad)
      end

      private def self.plane_box_overlap?(
        nx : Float64,
        ny : Float64,
        nz : Float64,
        vx : Float64,
        vy : Float64,
        vz : Float64,
        hx : Float64,
        hy : Float64,
        hz : Float64,
      ) : Bool
        min_x = nx > 0.0 ? -hx - vx : hx - vx
        max_x = nx > 0.0 ? hx - vx : -hx - vx
        min_y = ny > 0.0 ? -hy - vy : hy - vy
        max_y = ny > 0.0 ? hy - vy : -hy - vy
        min_z = nz > 0.0 ? -hz - vz : hz - vz
        max_z = nz > 0.0 ? hz - vz : -hz - vz

        return false if (nx * min_x + ny * min_y + nz * min_z) > 0.0
        (nx * max_x + ny * max_y + nz * max_z) >= 0.0
      end

      private def self.dilate(grid : Slice(Float32), w : Int32, h : Int32, d : Int32, passes : Int32) : Slice(Float32)
        src = grid
        stride_z = w * h

        passes.times do
          dst = Slice(Float32).new(src.size, 0.0_f32)
          d.times do |z|
            z_off = z * stride_z
            h.times do |y|
              row_off = z_off + y * w
              w.times do |x|
                idx = row_off + x
                val = src[idx]
                if val < 1.0_f32
                  val = 1.0_f32 if x > 0 && src[idx - 1] >= 1.0_f32
                  val = 1.0_f32 if x + 1 < w && src[idx + 1] >= 1.0_f32
                  val = 1.0_f32 if y > 0 && src[idx - w] >= 1.0_f32
                  val = 1.0_f32 if y + 1 < h && src[idx + w] >= 1.0_f32
                  val = 1.0_f32 if z > 0 && src[idx - stride_z] >= 1.0_f32
                  val = 1.0_f32 if z + 1 < d && src[idx + stride_z] >= 1.0_f32
                end
                dst[idx] = val
              end
            end
          end
          src = dst
        end

        src
      end
    end
  end
end
