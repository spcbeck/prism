module Prism
  # Portable SIMD kernels using Crystal `@[TargetFeature]` dispatch:
  # - `x86_64`: runtime CPUID + XGETBV detection for `+avx2,+fma` with scalar fallback
  # - `aarch64`: mandatory ARMv8-A `+neon`
  module SIMD
    private TWO_PI = ::Math::PI * 2.0

    {% if flag?(:x86_64) %}
      AVX2_FMA = detect_avx2_fma

      private def self.detect_avx2_fma : Bool
        max_leaf = 0_u32
        ebx = 0_u32
        ecx = 0_u32
        edx = 0_u32
        asm("cpuid" : "={eax}"(max_leaf), "={ebx}"(ebx), "={ecx}"(ecx), "={edx}"(edx) : "{eax}"(0_u32), "{ecx}"(0_u32))
        return false if max_leaf < 7_u32

        eax = 0_u32
        asm("cpuid" : "={eax}"(eax), "={ebx}"(ebx), "={ecx}"(ecx), "={edx}"(edx) : "{eax}"(1_u32), "{ecx}"(0_u32))
        return false unless (ecx & 0x1800_1000_u32) == 0x1800_1000_u32

        xcr0_lo = 0_u32
        xcr0_hi = 0_u32
        asm("xgetbv" : "={eax}"(xcr0_lo), "={edx}"(xcr0_hi) : "{ecx}"(0_u32))
        return false unless (xcr0_lo & 0x6_u32) == 0x6_u32

        asm("cpuid" : "={eax}"(eax), "={ebx}"(ebx), "={ecx}"(ecx), "={edx}"(edx) : "{eax}"(7_u32), "{ecx}"(0_u32))
        (ebx & (1_u32 << 5)) != 0_u32
      end

      @[TargetFeature("+avx2,+fma")]
      private def self.eval_sh9_avx2(
        sh_r : Pointer(Float64),
        sh_g : Pointer(Float64),
        sh_b : Pointer(Float64),
        dx : Float64,
        dy : Float64,
        dz : Float64,
      ) : {Float64, Float64, Float64}
        eval_sh9_core(sh_r, sh_g, sh_b, dx, dy, dz)
      end

      @[TargetFeature("+avx2,+fma")]
      private def self.integrate_brdf_texel_avx2(
        vx : Float64,
        vz : Float64,
        alpha : Float64,
        k : Float64,
        ndotv : Float64,
        samples : Int32,
      ) : {Float64, Float64}
        integrate_brdf_texel_core(vx, vz, alpha, k, ndotv, samples)
      end
    {% elsif flag?(:aarch64) %}
      @[TargetFeature("+neon")]
      private def self.eval_sh9_neon(
        sh_r : Pointer(Float64),
        sh_g : Pointer(Float64),
        sh_b : Pointer(Float64),
        dx : Float64,
        dy : Float64,
        dz : Float64,
      ) : {Float64, Float64, Float64}
        eval_sh9_core(sh_r, sh_g, sh_b, dx, dy, dz)
      end

      @[TargetFeature("+neon")]
      private def self.integrate_brdf_texel_neon(
        vx : Float64,
        vz : Float64,
        alpha : Float64,
        k : Float64,
        ndotv : Float64,
        samples : Int32,
      ) : {Float64, Float64}
        integrate_brdf_texel_core(vx, vz, alpha, k, ndotv, samples)
      end
    {% end %}

    def self.backend : String
      {% if flag?(:x86_64) %}
        AVX2_FMA ? "avx2+fma" : "scalar"
      {% elsif flag?(:aarch64) %}
        "neon"
      {% else %}
        "scalar"
      {% end %}
    end

    def self.eval_sh9(
      sh_r : Pointer(Float64),
      sh_g : Pointer(Float64),
      sh_b : Pointer(Float64),
      dx : Float64,
      dy : Float64,
      dz : Float64,
    ) : {Float64, Float64, Float64}
      {% if flag?(:x86_64) %}
        return eval_sh9_avx2(sh_r, sh_g, sh_b, dx, dy, dz) if AVX2_FMA
      {% elsif flag?(:aarch64) %}
        return eval_sh9_neon(sh_r, sh_g, sh_b, dx, dy, dz)
      {% end %}
      eval_sh9_core(sh_r, sh_g, sh_b, dx, dy, dz)
    end

    def self.integrate_brdf_texel(
      vx : Float64,
      vz : Float64,
      alpha : Float64,
      k : Float64,
      ndotv : Float64,
      samples : Int32,
    ) : {Float64, Float64}
      {% if flag?(:x86_64) %}
        return integrate_brdf_texel_avx2(vx, vz, alpha, k, ndotv, samples) if AVX2_FMA
      {% elsif flag?(:aarch64) %}
        return integrate_brdf_texel_neon(vx, vz, alpha, k, ndotv, samples)
      {% end %}
      integrate_brdf_texel_core(vx, vz, alpha, k, ndotv, samples)
    end

    @[AlwaysInline]
    private def self.eval_sh9_core(
      sh_r : Pointer(Float64),
      sh_g : Pointer(Float64),
      sh_b : Pointer(Float64),
      dx : Float64,
      dy : Float64,
      dz : Float64,
    ) : {Float64, Float64, Float64}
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

      rr = 0.0
      rg = 0.0
      rb = 0.0
      idx = 0
      while idx < 9
        w = basis[idx]
        rr += sh_r[idx] * w
        rg += sh_g[idx] * w
        rb += sh_b[idx] * w
        idx += 1
      end
      {Math.max(0.0, rr), Math.max(0.0, rg), Math.max(0.0, rb)}
    end

    @[AlwaysInline]
    private def self.integrate_brdf_texel_core(
      vx : Float64,
      vz : Float64,
      alpha : Float64,
      k : Float64,
      ndotv : Float64,
      samples : Int32,
    ) : {Float64, Float64}
      a2 = alpha * alpha
      inv_samples = 1.0 / samples.to_f64
      scale_acc = 0.0
      bias_acc = 0.0
      one_minus_k = 1.0 - k
      gv = ndotv / (ndotv * one_minus_k + k)

      idx = 0
      while idx < samples
        xi1 = idx.to_f64 * inv_samples
        bits = idx.to_u32
        b = ((bits & 0xFFFF0000_u32) >> 16) | ((bits & 0x0000FFFF_u32) << 16)
        b = ((b & 0xFF00FF00_u32) >> 8) | ((b & 0x00FF00FF_u32) << 8)
        b = ((b & 0xF0F0F0F0_u32) >> 4) | ((b & 0x0F0F0F0F_u32) << 4)
        b = ((b & 0xCCCCCCCC_u32) >> 2) | ((b & 0x33333333_u32) << 2)
        b = ((b & 0xAAAAAAAA_u32) >> 1) | ((b & 0x55555555_u32) << 1)
        xi2 = b.to_f64 * 2.3283064365386963e-10

        phi = TWO_PI * xi1
        cos_theta = ::Math.sqrt((1.0 - xi2) / Math.max(1.0 + (a2 - 1.0) * xi2, 1e-6))
        sin_theta = ::Math.sqrt(Math.max(1.0 - cos_theta * cos_theta, 0.0))

        hx = ::Math.cos(phi) * sin_theta
        hz = cos_theta

        vdoth = Math.max(vx * hx + vz * hz, 0.0)
        lz = 2.0 * vdoth * hz - vz

        ndotl = Math.max(lz, 0.0)
        ndoth = Math.max(hz, 0.0)

        if ndotl > 0.0
          gl = ndotl / (ndotl * one_minus_k + k)
          g_vis = ((gv * gl) * vdoth) / Math.max(ndoth * ndotv, 1e-5)
          fc = (1.0 - vdoth) ** 5.0
          scale_acc += (1.0 - fc) * g_vis
          bias_acc += fc * g_vis
        end
        idx += 1
      end

      {(scale_acc * inv_samples).clamp(0.0, 1.0), (bias_acc * inv_samples).clamp(0.0, 1.0)}
    end
  end
end
