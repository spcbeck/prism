module Prism
  module MathHelpers
  end

  module MathUtils
  end

  module NoiseMath
    TWO_PI    = ::Math::PI * 2.0
    INV_SQRT2 = 0.7071067811865476

    private GRAD2_LUT = Array({Float64, Float64}).new(32) do |i|
      ang = TWO_PI * i.to_f64 / 32.0
      {::Math.cos(ang), ::Math.sin(ang)}
    end

    private GRAD3_LUT = [
      {INV_SQRT2, INV_SQRT2, 0.0},
      {-INV_SQRT2, INV_SQRT2, 0.0},
      {INV_SQRT2, -INV_SQRT2, 0.0},
      {-INV_SQRT2, -INV_SQRT2, 0.0},
      {INV_SQRT2, 0.0, INV_SQRT2},
      {-INV_SQRT2, 0.0, INV_SQRT2},
      {INV_SQRT2, 0.0, -INV_SQRT2},
      {-INV_SQRT2, 0.0, -INV_SQRT2},
      {0.0, INV_SQRT2, INV_SQRT2},
      {0.0, -INV_SQRT2, INV_SQRT2},
      {0.0, INV_SQRT2, -INV_SQRT2},
      {0.0, -INV_SQRT2, -INV_SQRT2},
      {INV_SQRT2, INV_SQRT2, 0.0},
      {-INV_SQRT2, INV_SQRT2, 0.0},
      {0.0, -INV_SQRT2, INV_SQRT2},
      {0.0, -INV_SQRT2, -INV_SQRT2},
    ]

    def self.fract(x : Float64) : Float64
      x - x.floor
    end

    def self.wrap_int(x : Int32, period : Int32) : Int32
      return 0 if period <= 0
      if (period & (period - 1)) == 0
        x & (period - 1)
      else
        ((x % period) + period) % period
      end
    end

    def self.wrap_f(x : Float64, period : Float64) : Float64
      return 0.0 if period <= 0.0
      x - (x / period).floor * period
    end

    def self.clamp01(x : Float64) : Float64
      x.clamp(0.0, 1.0)
    end

    def self.mix(a : Float64, b : Float64, t : Float64) : Float64
      a + (b - a) * t
    end

    def self.smoothstep(edge0 : Float64, edge1 : Float64, x : Float64) : Float64
      denom = edge1 - edge0
      if denom.abs < 1e-12
        return x >= edge1 ? 1.0 : 0.0
      end
      t = clamp01((x - edge0) / denom)
      t * t * (3.0 - 2.0 * t)
    end

    def self.hash22(px : Float64, py : Float64) : {Float64, Float64}
      d0 = px * 127.1 + py * 311.7
      d1 = px * 269.5 + py * 183.3
      {fract(::Math.sin(d0) * 43758.5453123), fract(::Math.sin(d1) * 43758.5453123)}
    end

    def self.grad2_periodic(cx : Float64, cy : Float64, px : Float64, py : Float64) : {Float64, Float64}
      wx = wrap_f(cx, px)
      wy = wrap_f(cy, py)
      rx, _ = hash22(wx, wy)
      GRAD2_LUT.unsafe_fetch((rx * 32.0).to_i32 & 31)
    end

    def self.gnoise2_periodic_aniso(u : Float64, v : Float64, period_x : Float64, period_y : Float64) : Float64
      px = u * period_x
      py = v * period_y
      ix = px.floor
      iy = py.floor
      fx = px - ix
      fy = py - iy

      ux = fx * fx * fx * (fx * (fx * 6.0 - 15.0) + 10.0)
      uy = fy * fy * fy * (fy * (fy * 6.0 - 15.0) + 10.0)

      g00x, g00y = grad2_periodic(ix, iy, period_x, period_y)
      g10x, g10y = grad2_periodic(ix + 1.0, iy, period_x, period_y)
      g01x, g01y = grad2_periodic(ix, iy + 1.0, period_x, period_y)
      g11x, g11y = grad2_periodic(ix + 1.0, iy + 1.0, period_x, period_y)

      n00 = g00x * fx + g00y * fy
      n10 = g10x * (fx - 1.0) + g10y * fy
      n01 = g01x * fx + g01y * (fy - 1.0)
      n11 = g11x * (fx - 1.0) + g11y * (fy - 1.0)

      mix(mix(n00, n10, ux), mix(n01, n11, ux), uy)
    end

    def self.gnoise2_periodic(u : Float64, v : Float64, period : Float64) : Float64
      gnoise2_periodic_aniso(u, v, period, period)
    end

    # Returns `{f1_dist, f2_minus_f1}` with periodic wrapping on `[0, 1)^2`.
    def self.worley2_edge_periodic(u : Float64, v : Float64, period : Float64) : {Float64, Float64}
      px = u * period
      py = v * period
      cx = px.floor
      cy = py.floor
      fx = px - cx
      fy = py - cy

      d1 = 8.0
      d2 = 8.0
      -1.upto(1) do |gy|
        -1.upto(1) do |gx|
          wx = wrap_f(cx + gx.to_f64, period)
          wy = wrap_f(cy + gy.to_f64, period)
          rx, ry = hash22(wx + period * 0.41, wy + period * 0.83)
          dx = gx.to_f64 + (0.14 + 0.72 * rx) - fx
          dy = gy.to_f64 + (0.14 + 0.72 * ry) - fy
          d = ::Math.sqrt(dx * dx + dy * dy)
          if d < d1
            d2 = d1
            d1 = d
          elsif d < d2
            d2 = d
          end
        end
      end

      {clamp01(d1), clamp01(d2 - d1)}
    end

    def self.perlin_fbm2(u : Float64, v : Float64, base_period : Float64, octaves : Int32) : Float64
      return 0.0 if octaves <= 0
      val = 0.0
      amp = 0.5
      period = base_period
      norm = 0.0
      octaves.times do
        val += amp * (gnoise2_periodic(u, v, period) * 0.5 + 0.5)
        norm += amp
        period *= 2.0
        amp *= 0.5
      end
      clamp01(val / norm)
    end

    def self.ridged_fbm2_aniso(u : Float64, v : Float64, base_px : Float64, base_py : Float64, octaves : Int32) : Float64
      return 0.0 if octaves <= 0
      val = 0.0
      amp = 0.5
      px = base_px
      py = base_py
      weight = 1.0
      norm = 0.0
      octaves.times do
        n = 1.0 - gnoise2_periodic_aniso(u, v, px, py).abs
        n = n * n * weight
        weight = (n * 1.75).clamp(0.2, 1.0)
        val += amp * n
        norm += amp
        px *= 2.0
        py *= 2.0
        amp *= 0.5
      end
      clamp01(val / norm)
    end

    def self.ridged_fbm2(u : Float64, v : Float64, base_period : Float64, octaves : Int32) : Float64
      ridged_fbm2_aniso(u, v, base_period, base_period, octaves)
    end

    def self.worley_fbm2(u : Float64, v : Float64, base_period : Float64, octaves : Int32 = 3) : Float64
      return 0.0 if octaves <= 0
      if octaves == 3
        w0 = 1.0 - worley2_edge_periodic(u, v, base_period)[0]
        w1 = 1.0 - worley2_edge_periodic(u + 0.17, v + 0.31, base_period * 2.0)[0]
        w2 = 1.0 - worley2_edge_periodic(u + 0.43, v + 0.13, base_period * 4.0)[0]
        return clamp01(w0 * 0.625 + w1 * 0.25 + w2 * 0.125)
      end

      val = 0.0
      amp = 0.625
      norm = 0.0
      period = base_period
      octaves.times do |oct|
        ou = oct == 0 ? 0.0 : oct.to_f64 * 0.17
        ov = oct == 0 ? 0.0 : oct.to_f64 * 0.31
        w = 1.0 - worley2_edge_periodic(u + ou, v + ov, period)[0]
        val += w * amp
        norm += amp
        period *= 2.0
        amp *= 0.4
      end
      clamp01(val / norm)
    end

    def self.micro_crater_periodic(u : Float64, v : Float64, period : Float64) : Float64
      px = u * period
      py = v * period
      cx = px.floor
      cy = py.floor
      fx = px - cx
      fy = py - cy
      h_acc = 0.0

      -1.upto(1) do |gy|
        -1.upto(1) do |gx|
          wx = wrap_f(cx + gx.to_f64, period)
          wy = wrap_f(cy + gy.to_f64, period)
          rx, ry = hash22(wx + period * 0.37, wy + period * 0.71)
          next if rx < 0.45

          center_x = gx.to_f64 + 0.28 + 0.44 * rx
          center_y = gy.to_f64 + 0.28 + 0.44 * ry
          dx = center_x - fx
          dy = center_y - fy
          d = ::Math.sqrt(dx * dx + dy * dy)
          rad = mix(0.18, 0.32, ry)
          r = d / rad
          next if r >= 1.50

          fade = 1.0 - smoothstep(1.05, 1.50, r)
          bowl = (smoothstep(0.15, 0.90, r) - 1.0) * (1.0 - smoothstep(0.88, 1.04, r))
          rim_d = (r - 0.96) / 0.22
          rim = ::Math.exp(-rim_d * rim_d) * 0.40 * fade
          h_acc += bowl * 0.42 + rim
        end
      end

      h_acc.clamp(-0.5, 0.4)
    end

    def self.hash31(ix : Int32, iy : Int32, iz : Int32) : Float64
      n = ix.to_u32 &* 374761393_u32 &+ iy.to_u32 &* 668265263_u32 &+ iz.to_u32 &* 1274126177_u32
      n = (n ^ (n >> 13)) &* 1274126177_u32
      n = n ^ (n >> 16)
      (n & 0x00FFFFFF_u32).to_f64 / 16777215.0
    end

    def self.hash33(ix : Int32, iy : Int32, iz : Int32) : {Float64, Float64, Float64}
      {
        hash31(ix &+ 13, iy &+ 29, iz &+ 47),
        hash31(ix &+ 71, iy &+ 113, iz &+ 19),
        hash31(ix &+ 37, iy &+ 53, iz &+ 89),
      }
    end

    def self.periodic_value3(u : Float64, v : Float64, w : Float64, period : Int32) : Float64
      return 0.0 if period <= 0
      spx = u * period.to_f64
      spy = v * period.to_f64
      spz = w * period.to_f64

      ix = spx.floor.to_i32
      iy = spy.floor.to_i32
      iz = spz.floor.to_i32

      fx = spx - ix.to_f64
      fy = spy - iy.to_f64
      fz = spz - iz.to_f64

      ux = fx * fx * (3.0 - 2.0 * fx)
      uy = fy * fy * (3.0 - 2.0 * fy)
      uz = fz * fz * (3.0 - 2.0 * fz)

      x0 = wrap_int(ix, period)
      x1 = wrap_int(ix + 1, period)
      y0 = wrap_int(iy, period)
      y1 = wrap_int(iy + 1, period)
      z0 = wrap_int(iz, period)
      z1 = wrap_int(iz + 1, period)

      c000 = hash31(x0, y0, z0)
      c100 = hash31(x1, y0, z0)
      c010 = hash31(x0, y1, z0)
      c110 = hash31(x1, y1, z0)
      c001 = hash31(x0, y0, z1)
      c101 = hash31(x1, y0, z1)
      c011 = hash31(x0, y1, z1)
      c111 = hash31(x1, y1, z1)

      mx00 = mix(c000, c100, ux)
      mx10 = mix(c010, c110, ux)
      mx01 = mix(c001, c101, ux)
      mx11 = mix(c011, c111, ux)

      my0 = mix(mx00, mx10, uy)
      my1 = mix(mx01, mx11, uy)
      mix(my0, my1, uz)
    end

    def self.periodic_perlin3(u : Float64, v : Float64, w : Float64, period : Int32) : Float64
      clamp01(periodic_perlin3_grad(u, v, w, period)[0] * 0.5 + 0.5)
    end

    # Evaluates periodic quintic Perlin noise on `[0, 1)^3` along with its
    # exact analytical spatial gradient `{val, dval_du, dval_dv, dval_dw}`, where `val ∈ [-1, 1]`.
    def self.periodic_perlin3_grad(u : Float64, v : Float64, w : Float64, period : Int32) : {Float64, Float64, Float64, Float64}
      return {0.0, 0.0, 0.0, 0.0} if period <= 0
      pf = period.to_f64
      spx = u * pf
      spy = v * pf
      spz = w * pf

      ix = spx.floor.to_i32
      iy = spy.floor.to_i32
      iz = spz.floor.to_i32

      fx = spx - ix.to_f64
      fy = spy - iy.to_f64
      fz = spz - iz.to_f64

      ux = fx * fx * fx * (fx * (fx * 6.0 - 15.0) + 10.0)
      uy = fy * fy * fy * (fy * (fy * 6.0 - 15.0) + 10.0)
      uz = fz * fz * fz * (fz * (fz * 6.0 - 15.0) + 10.0)

      fxm1 = fx - 1.0
      fym1 = fy - 1.0
      fzm1 = fz - 1.0

      dux = 30.0 * fx * fx * fxm1 * fxm1
      duy = 30.0 * fy * fy * fym1 * fym1
      duz = 30.0 * fz * fz * fzm1 * fzm1

      x0 = wrap_int(ix, period)
      x1 = wrap_int(ix + 1, period)
      y0 = wrap_int(iy, period)
      y1 = wrap_int(iy + 1, period)
      z0 = wrap_int(iz, period)
      z1 = wrap_int(iz + 1, period)

      g000x, g000y, g000z = grad3_vec(x0, y0, z0)
      g100x, g100y, g100z = grad3_vec(x1, y0, z0)
      g010x, g010y, g010z = grad3_vec(x0, y1, z0)
      g110x, g110y, g110z = grad3_vec(x1, y1, z0)
      g001x, g001y, g001z = grad3_vec(x0, y0, z1)
      g101x, g101y, g101z = grad3_vec(x1, y0, z1)
      g011x, g011y, g011z = grad3_vec(x0, y1, z1)
      g111x, g111y, g111z = grad3_vec(x1, y1, z1)

      n000 = g000x * fx + g000y * fy + g000z * fz
      n100 = g100x * fxm1 + g100y * fy + g100z * fz
      n010 = g010x * fx + g010y * fym1 + g010z * fz
      n110 = g110x * fxm1 + g110y * fym1 + g110z * fz
      n001 = g001x * fx + g001y * fy + g001z * fzm1
      n101 = g101x * fxm1 + g101y * fy + g101z * fzm1
      n011 = g011x * fx + g011y * fym1 + g011z * fzm1
      n111 = g111x * fxm1 + g111y * fym1 + g111z * fzm1

      k0 = n000
      k1 = n100 - n000
      k2 = n010 - n000
      k3 = n001 - n000
      k4 = n000 - n100 - n010 + n110
      k5 = n000 - n010 - n001 + n011
      k6 = n000 - n100 - n001 + n101
      k7 = -n000 + n100 + n010 - n110 + n001 - n101 - n011 + n111

      val = k0 + k1 * ux + k2 * uy + k3 * uz + k4 * ux * uy + k5 * uy * uz + k6 * uz * ux + k7 * ux * uy * uz

      gx = mix(mix(mix(g000x, g100x, ux), mix(g010x, g110x, ux), uy), mix(mix(g001x, g101x, ux), mix(g011x, g111x, ux), uy), uz)
      gy = mix(mix(mix(g000y, g100y, ux), mix(g010y, g110y, ux), uy), mix(mix(g001y, g101y, ux), mix(g011y, g111y, ux), uy), uz)
      gz = mix(mix(mix(g000z, g100z, ux), mix(g010z, g110z, ux), uy), mix(mix(g001z, g101z, ux), mix(g011z, g111z, ux), uy), uz)

      dfx = gx + dux * (k1 + k4 * uy + k6 * uz + k7 * uy * uz)
      dfy = gy + duy * (k2 + k5 * uz + k4 * ux + k7 * uz * ux)
      dfz = gz + duz * (k3 + k6 * ux + k5 * uy + k7 * ux * uy)

      {val, dfx * pf, dfy * pf, dfz * pf}
    end

    # Evaluates strictly periodic, divergence-free 3D curl noise (`∇ × ψ`) from
    # three decorrelated periodic vector-potential components on `[0, 1)^3`.
    def self.periodic_curl3(u : Float64, v : Float64, w : Float64, period : Int32) : {Float64, Float64, Float64}
      return {0.0, 0.0, 0.0} if period <= 0
      _, _, dpx_dv, dpx_dw = periodic_perlin3_grad(u, v, w, period)
      _, dpy_du, _, dpy_dw = periodic_perlin3_grad(u + 0.317, v + 0.613, w + 0.191, period)
      _, dpz_du, dpz_dv, _ = periodic_perlin3_grad(u + 0.731, v + 0.179, w + 0.523, period)

      inv_p = 1.0 / period.to_f64
      cx = (dpz_dv - dpy_dw) * inv_p
      cy = (dpx_dw - dpz_du) * inv_p
      cz = (dpy_du - dpx_dv) * inv_p
      {cx, cy, cz}
    end

    # Evaluates multi-octave periodic divergence-free 3D FBM curl noise on `[0, 1)^3`.
    # Returns `{nx, ny, nz, mag}` with flow components in `[-1, 1]` and vorticity `mag` in `[0, 1]`.
    def self.periodic_fbm_curl3(u : Float64, v : Float64, w : Float64, base_period : Int32, octaves : Int32 = 2) : {Float64, Float64, Float64, Float64}
      return {0.0, 0.0, 0.0, 0.0} if octaves <= 0 || base_period <= 0
      ax = 0.0
      ay = 0.0
      az = 0.0
      amp = 0.54
      norm = 0.0
      p = base_period
      octaves.times do |idx|
        shift = idx.to_f64 * 0.19
        cx, cy, cz = periodic_curl3(u + shift, v + shift * 1.37, w + shift * 0.73, p)
        ax += amp * cx
        ay += amp * cy
        az += amp * cz
        norm += amp
        p *= 2
        amp *= 0.5
      end

      inv_norm = 1.0 / norm
      vx = ax * inv_norm
      vy = ay * inv_norm
      vz = az * inv_norm

      sx = (vx * 0.42).clamp(-1.0, 1.0)
      sy = (vy * 0.42).clamp(-1.0, 1.0)
      sz = (vz * 0.42).clamp(-1.0, 1.0)
      mag = clamp01(::Math.sqrt(vx * vx + vy * vy + vz * vz) * 0.42)
      {sx, sy, sz, mag}
    end

    def self.periodic_worley3(u : Float64, v : Float64, w : Float64, period : Int32) : Float64
      return 0.0 if period <= 0
      spx = u * period.to_f64
      spy = v * period.to_f64
      spz = w * period.to_f64

      cx = spx.floor.to_i32
      cy = spy.floor.to_i32
      cz = spz.floor.to_i32

      fx = spx - cx.to_f64
      fy = spy - cy.to_f64
      fz = spz - cz.to_f64

      min_d2 = 4.0
      -1.upto(1) do |dz|
        nz = wrap_int(cz + dz, period)
        -1.upto(1) do |dy|
          ny = wrap_int(cy + dy, period)
          -1.upto(1) do |dx|
            nx = wrap_int(cx + dx, period)
            rx, ry, rz = hash33(nx, ny, nz)
            ox = dx.to_f64 + rx - fx
            oy = dy.to_f64 + ry - fy
            oz = dz.to_f64 + rz - fz
            d2 = ox * ox + oy * oy + oz * oz
            min_d2 = d2 if d2 < min_d2
          end
        end
      end

      1.0 - clamp01(::Math.sqrt(min_d2))
    end

    def self.periodic_fbm3(u : Float64, v : Float64, w : Float64, base_period : Int32, octaves : Int32 = 3) : Float64
      return 0.0 if octaves <= 0
      val = 0.0
      amp = 0.54
      norm = 0.0
      p = base_period
      octaves.times do |i|
        shift = i.to_f64 * 0.17
        val += amp * periodic_value3(u + shift, v + shift, w + shift, p)
        norm += amp
        p *= 2
        amp *= 0.5
      end
      clamp01(val / norm)
    end

    private def self.grad3_vec(ix : Int32, iy : Int32, iz : Int32) : {Float64, Float64, Float64}
      n = ix.to_u32 &* 374761393_u32 &+ iy.to_u32 &* 668265263_u32 &+ iz.to_u32 &* 1274126177_u32
      n = (n ^ (n >> 13)) &* 1274126177_u32
      GRAD3_LUT.unsafe_fetch(((n ^ (n >> 16)) & 15_u32).to_i32)
    end

    private def self.grad3_dot(ix : Int32, iy : Int32, iz : Int32, dx : Float64, dy : Float64, dz : Float64) : Float64
      gx, gy, gz = grad3_vec(ix, iy, iz)
      gx * dx + gy * dy + gz * dz
    end
  end
end
