require "luster"
require "../parallel"

module Prism
  # Pure-Crystal 3D Spatiotemporal Blue Noise (STBN) generator for temporal TAA,
  # volumetric dithering, and Monte Carlo integration in Godot 4 `CompressedTexture3D`.
  module STBN
    private struct SplitMix64
      @state : UInt64

      def initialize(seed : UInt64)
        @state = seed == 0_u64 ? 0x9E37_79B9_7F4A_7C15_u64 : seed
      end

      def next_u64 : UInt64
        @state &+= 0x9E37_79B9_7F4A_7C15_u64
        z = @state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9_u64
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB_u64
        z ^ (z >> 31)
      end

      def next_f64 : Float64
        (next_u64 >> 11).to_f64 * (1.0 / 9007199254740992.0)
      end
    end

    def self.generate_channel(
      width : Int32,
      height : Int32,
      depth : Int32,
      seed : UInt64,
      iterations : Int32 = 10,
      sigma_xy : Float64 = 1.3,
      sigma_z : Float64 = 0.9,
      jobs : Int32 = Parallel.default_jobs,
    ) : Slice(Float32)
      raise ValidationError.new("STBN dimensions must be positive (got #{width}x#{height}x#{depth})") if width <= 0 || height <= 0 || depth <= 0

      slice_n = width * height
      total = slice_n * depth
      vol = Slice(Float64).new(total, 0.0)
      rng = SplitMix64.new(seed)
      i = 0
      while i < total
        vol[i] = rng.next_f64
        i += 1
      end

      rx = Math.min(4, width // 2)
      ry = Math.min(4, height // 2)
      rz = Math.min(2, depth // 2)
      kx = gaussian_kernel(rx, sigma_xy)
      ky = gaussian_kernel(ry, sigma_xy)
      kz = gaussian_kernel(rz, sigma_z)
      center_w = kx[rx] * ky[ry] * kz[rz]
      neighbor_scale = 1.0 - center_w > 1e-9 ? 1.5 / (1.0 - center_w) : 0.85

      tmp1 = Slice(Float64).new(total, 0.0)
      tmp2 = Slice(Float64).new(total, 0.0)
      inv_n = 1.0 / slice_n.to_f64

      vol_ptr = vol.to_unsafe
      tmp1_ptr = tmp1.to_unsafe
      tmp2_ptr = tmp2.to_unsafe
      kx_ptr = kx.to_unsafe
      ky_ptr = ky.to_unsafe
      kz_ptr = kz.to_unsafe

      iterations.times do
        # Separable 3D toroidal Gaussian low-pass filter: X -> Y -> Z
        Parallel.each_index(depth, jobs: jobs) do |z|
          z_base = z * slice_n
          height.times do |y|
            row_base = z_base + y * width
            width.times do |x|
              sum = 0.0
              dx = -rx
              while dx <= rx
                sx = (x + dx) % width
                sx += width if sx < 0
                sum += vol_ptr[row_base + sx] * kx_ptr[dx + rx]
                dx += 1
              end
              tmp1_ptr[row_base + x] = sum
            end
          end
        end

        Parallel.each_index(depth, jobs: jobs) do |z|
          z_base = z * slice_n
          height.times do |y|
            row_base = z_base + y * width
            width.times do |x|
              sum = 0.0
              dy = -ry
              while dy <= ry
                sy = (y + dy) % height
                sy += height if sy < 0
                sum += tmp1_ptr[z_base + sy * width + x] * ky_ptr[dy + ry]
                dy += 1
              end
              tmp2_ptr[row_base + x] = sum
            end
          end
        end

        Parallel.each_index(depth, jobs: jobs) do |z|
          z_base = z * slice_n
          indices = Array(Int32).new(slice_n) { |idx| idx }

          slice_n.times do |idx|
            sum = 0.0
            dz = -rz
            while dz <= rz
              sz = (z + dz) % depth
              sz += depth if sz < 0
              sum += tmp2_ptr[sz * slice_n + idx] * kz_ptr[dz + rz]
              dz += 1
            end
            blurred = sum
            cur = vol_ptr[z_base + idx]
            neighbors = 1.0 - center_w > 1e-9 ? (blurred - cur * center_w) : blurred
            vol_ptr[z_base + idx] = cur - neighbor_scale * neighbors
          end

          indices.sort! { |a, b| vol_ptr[z_base + a] <=> vol_ptr[z_base + b] }
          indices.each_with_index do |cell_idx, rank|
            vol_ptr[z_base + cell_idx] = (rank.to_f64 + 0.5) * inv_n
          end
        end
      end

      out = Slice(Float32).new(total, 0.0_f32)
      total.times { |idx| out[idx] = vol_ptr[idx].clamp(0.0, 1.0).to_f32 }
      out
    end

    def self.render_3d_sheet(
      width : Int32,
      height : Int32,
      depth : Int32,
      cols : Int32,
      sheet_w : Int32,
      sheet_h : Int32,
      jobs : Int32 = Parallel.default_jobs,
      seed : UInt64 = 0x57B4_3D00_u64,
    ) : Luster::Image
      c0 = generate_channel(width, height, depth, seed, jobs: jobs)
      c1 = generate_channel(width, height, depth, seed &+ 0x9E37_79B9_7F4A_7C15_u64, jobs: jobs)
      c2 = generate_channel(width, height, depth, seed &+ 0x3C6E_F372_FE94_F82A_u64, jobs: jobs)
      c3 = generate_channel(width, height, depth, seed &+ 0xDA44_2D2C_7DE9_743F_u64, jobs: jobs)

      img = Luster::Image.new(sheet_w, sheet_h, Luster::ColorSpace::Linear)
      pix = img.pixels

      Parallel.each_index(depth, jobs: jobs) do |z|
        tile_x = z % cols
        tile_y = z // cols
        base_x = tile_x * width
        base_y = tile_y * height
        z_base = z * width * height

        height.times do |y|
          sheet_row = (base_y + y) * sheet_w
          row_off = z_base + y * width
          width.times do |x|
            s_idx = row_off + x
            d_idx = (sheet_row + base_x + x) * 4
            pix[d_idx] = c0[s_idx]
            pix[d_idx + 1] = c1[s_idx]
            pix[d_idx + 2] = c2[s_idx]
            pix[d_idx + 3] = c3[s_idx]
          end
        end
      end

      img
    end

    private def self.gaussian_kernel(radius : Int32, sigma : Float64) : Array(Float64)
      return [1.0] if radius <= 0 || sigma <= 0.0
      two_s2 = 2.0 * sigma * sigma
      k = Array(Float64).new(radius * 2 + 1) do |idx|
        d = (idx - radius).to_f64
        Math.exp(-(d * d) / two_s2)
      end
      sum = k.sum
      inv = sum > 0.0 ? 1.0 / sum : 1.0
      k.map { |v| v * inv }
    end
  end
end
