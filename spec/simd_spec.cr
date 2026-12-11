require "./spec_helper"

describe Prism::SIMD do
  it "reports an active SIMD backend" do
    backend = Prism::SIMD.backend
    backend.should_not be_empty
    {% if flag?(:aarch64) %}
      backend.should eq("neon")
    {% end %}
  end

  it "matches scalar reference for eval_sh9 across positive and clamped directions" do
    sh_r = StaticArray(Float64, 9).new { |i| (i + 1) * 0.125 }
    sh_g = StaticArray(Float64, 9).new { |i| (9 - i) * 0.1 - 0.45 }
    sh_b = StaticArray(Float64, 9).new { |i| ((i % 3) - 1) * 0.25 }

    [{0.0, 1.0, 0.0}, {0.577350269, -0.577350269, 0.577350269}, {-0.70710678, 0.0, -0.70710678}].each do |dx, dy, dz|
      basis = StaticArray(Float64, 9).new(0.0)
      basis[0] = 1.0
      basis[1] = dy
      basis[2] = dz
      basis[3] = dx
      basis[4] = dx * dy
      basis[5] = dy * dz
      basis[6] = 3.0 * dz * dz - 1.0
      basis[7] = dx * dz
      basis[8] = dx * dx - dy * dy

      exp_r = Math.max(0.0, (0...9).sum { |i| sh_r[i] * basis[i] })
      exp_g = Math.max(0.0, (0...9).sum { |i| sh_g[i] * basis[i] })
      exp_b = Math.max(0.0, (0...9).sum { |i| sh_b[i] * basis[i] })

      rr, rg, rb = Prism::SIMD.eval_sh9(sh_r.to_unsafe, sh_g.to_unsafe, sh_b.to_unsafe, dx, dy, dz)
      rr.should be_close(exp_r, 1e-12)
      rg.should be_close(exp_g, 1e-12)
      rb.should be_close(exp_b, 1e-12)
    end
  end

  it "matches scalar GGX BRDF integration within floating-point precision" do
    samples = 64
    [0.1, 0.5, 0.95].each do |rough|
      alpha = rough * rough
      k = alpha * 0.5
      [0.2, 0.65, 0.98].each do |ndotv|
        vx = Math.sqrt(Math.max(1.0 - ndotv * ndotv, 0.0))
        vz = ndotv

        a2 = alpha * alpha
        inv_samples = 1.0 / samples.to_f64
        scale_acc = 0.0
        bias_acc = 0.0
        samples.times do |idx|
          xi1 = idx.to_f64 * inv_samples
          b = idx.to_u32
          b = ((b & 0xFFFF0000_u32) >> 16) | ((b & 0x0000FFFF_u32) << 16)
          b = ((b & 0xFF00FF00_u32) >> 8) | ((b & 0x00FF00FF_u32) << 8)
          b = ((b & 0xF0F0F0F0_u32) >> 4) | ((b & 0x0F0F0F0F_u32) << 4)
          b = ((b & 0xCCCCCCCC_u32) >> 2) | ((b & 0x33333333_u32) << 2)
          b = ((b & 0xAAAAAAAA_u32) >> 1) | ((b & 0x55555555_u32) << 1)
          xi2 = b.to_f64 * 2.3283064365386963e-10
          phi = Math::PI * 2.0 * xi1
          cos_theta = Math.sqrt((1.0 - xi2) / Math.max(1.0 + (a2 - 1.0) * xi2, 1e-6))
          sin_theta = Math.sqrt(Math.max(1.0 - cos_theta * cos_theta, 0.0))
          hx = Math.cos(phi) * sin_theta
          hz = cos_theta
          vdoth = Math.max(vx * hx + vz * hz, 0.0)
          lz = 2.0 * vdoth * hz - vz
          ndotl = Math.max(lz, 0.0)
          ndoth = Math.max(hz, 0.0)
          if ndotl > 0.0
            gv = ndotv / (ndotv * (1.0 - k) + k)
            gl = ndotl / (ndotl * (1.0 - k) + k)
            g_vis = ((gv * gl) * vdoth) / Math.max(ndoth * ndotv, 1e-5)
            fc = (1.0 - vdoth) ** 5.0
            scale_acc += (1.0 - fc) * g_vis
            bias_acc += fc * g_vis
          end
        end

        exp_scale = (scale_acc * inv_samples).clamp(0.0, 1.0)
        exp_bias = (bias_acc * inv_samples).clamp(0.0, 1.0)
        got_scale, got_bias = Prism::SIMD.integrate_brdf_texel(vx, vz, alpha, k, ndotv, samples)
        got_scale.should be_close(exp_scale, 1e-12)
        got_bias.should be_close(exp_bias, 1e-12)
      end
    end
  end
end
