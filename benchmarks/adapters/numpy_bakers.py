import math
import os
import struct
import sys
import zlib
import numpy as np


def write_png_rgba(path: str, rgba: np.ndarray) -> None:
    h, w, c = rgba.shape
    assert c == 4
    raw = b"".join(b"\x00" + rgba[y].tobytes() for y in range(h))
    compressed = zlib.compress(raw, level=4)

    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", compressed) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)


def write_hdr(path: str, rgb: np.ndarray) -> None:
    h, w, _ = rgb.shape
    rgb = np.maximum(rgb, 0.0).astype(np.float32)
    max_c = np.max(rgb, axis=2)
    rgbe = np.zeros((h, w, 4), dtype=np.uint8)
    mask = max_c > 1e-32
    mant, exp = np.frexp(max_c[mask])
    scale = (mant * 256.0) / max_c[mask]
    rgbe[mask, 0] = np.clip(rgb[mask, 0] * scale, 0, 255).astype(np.uint8)
    rgbe[mask, 1] = np.clip(rgb[mask, 1] * scale, 0, 255).astype(np.uint8)
    rgbe[mask, 2] = np.clip(rgb[mask, 2] * scale, 0, 255).astype(np.uint8)
    rgbe[mask, 3] = np.clip(exp + 128, 0, 255).astype(np.uint8)
    header = f"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y {h} +X {w}\n".encode("ascii")
    with open(path, "wb") as f:
        f.write(header)
        f.write(rgbe.tobytes())


def value_noise_2d(u: np.ndarray, v: np.ndarray, period: int, seed: int) -> np.ndarray:
    ix = np.floor(u * period).astype(np.int32)
    iy = np.floor(v * period).astype(np.int32)
    fx = (u * period) - ix
    fy = (v * period) - iy
    sx = fx * fx * (3.0 - 2.0 * fx)
    sy = fy * fy * (3.0 - 2.0 * fy)

    def h2(x, y):
        px = np.mod(x, period).astype(np.int64)
        py = np.mod(y, period).astype(np.int64)
        n = (px * 374761393 + py * 668265263 + seed * 1442695041) & 0x7FFFFFFF
        n = ((n ^ (n >> 13)) * 1274126177) & 0x7FFFFFFF
        return (n & 0xFFFF).astype(np.float32) / 65535.0

    n00 = h2(ix, iy)
    n10 = h2(ix + 1, iy)
    n01 = h2(ix, iy + 1)
    n11 = h2(ix + 1, iy + 1)
    nx0 = n00 + sx * (n10 - n00)
    nx1 = n01 + sx * (n11 - n01)
    return nx0 + sy * (nx1 - nx0)


def fbm_2d(u: np.ndarray, v: np.ndarray, base_period: int, octaves: int, seed: int) -> np.ndarray:
    acc = np.zeros_like(u, dtype=np.float32)
    amp = 0.5
    norm = 0.0
    for o in range(octaves):
        acc += amp * value_noise_2d(u, v, base_period * (1 << o), seed + o * 31)
        norm += amp
        amp *= 0.5
    return acc / norm


def bake_2d(out_path: str, size: int = 512) -> None:
    lin = (np.arange(size, dtype=np.float32) + 0.5) / size
    u, v = np.meshgrid(lin, lin)
    r = fbm_2d(u, v, 4, 4, 101)
    g = fbm_2d(u, v, 6, 4, 202)
    b = 1.0 - np.abs(2.0 * fbm_2d(u, v, 4, 4, 303) - 1.0)
    a = fbm_2d(u, v, 8, 3, 404)
    rgba = np.stack([r, g, b, a], axis=2)
    write_png_rgba(out_path, np.clip(rgba * 255.0 + 0.5, 0, 255).astype(np.uint8))


def value_noise_3d(u: np.ndarray, v: np.ndarray, w: np.ndarray, period: int, seed: int) -> np.ndarray:
    ix = np.floor(u * period).astype(np.int32)
    iy = np.floor(v * period).astype(np.int32)
    iz = np.floor(w * period).astype(np.int32)
    fx = (u * period) - ix
    fy = (v * period) - iy
    fz = (w * period) - iz
    sx = fx * fx * (3.0 - 2.0 * fx)
    sy = fy * fy * (3.0 - 2.0 * fy)
    sz = fz * fz * (3.0 - 2.0 * fz)

    def h3(x, y, z):
        px = np.mod(x, period).astype(np.int64)
        py = np.mod(y, period).astype(np.int64)
        pz = np.mod(z, period).astype(np.int64)
        n = (px * 374761393 + py * 668265263 + pz * 2147483647 + seed * 1597334677) & 0x7FFFFFFF
        n = ((n ^ (n >> 13)) * 1274126177) & 0x7FFFFFFF
        return (n & 0xFFFF).astype(np.float32) / 65535.0

    c000 = h3(ix, iy, iz)
    c100 = h3(ix + 1, iy, iz)
    c010 = h3(ix, iy + 1, iz)
    c110 = h3(ix + 1, iy + 1, iz)
    c001 = h3(ix, iy, iz + 1)
    c101 = h3(ix + 1, iy, iz + 1)
    c011 = h3(ix, iy + 1, iz + 1)
    c111 = h3(ix + 1, iy + 1, iz + 1)

    c00 = c000 + sx * (c100 - c000)
    c10 = c010 + sx * (c110 - c010)
    c01 = c001 + sx * (c101 - c001)
    c11 = c011 + sx * (c111 - c011)
    c0 = c00 + sy * (c10 - c00)
    c1 = c01 + sy * (c11 - c01)
    return c0 + sz * (c1 - c0)


def bake_3d(out_path: str, n: int = 64) -> None:
    lin = (np.arange(n, dtype=np.float32) + 0.5) / n
    z, y, x = np.meshgrid(lin, lin, lin, indexing="ij")
    acc = np.zeros((n, n, n), dtype=np.float32)
    amp = 0.5
    norm = 0.0
    for o in range(4):
        acc += amp * value_noise_3d(x, y, z, 4 * (1 << o), 500 + o * 17)
        norm += amp
        amp *= 0.5
    vol = acc / norm
    cols = int(math.ceil(math.sqrt(n)))
    rows = int(math.ceil(n / cols))
    sheet = np.zeros((rows * n, cols * n, 4), dtype=np.uint8)
    u8 = np.clip(vol * 255.0 + 0.5, 0, 255).astype(np.uint8)
    for zi in range(n):
        r = zi // cols
        c = zi % cols
        sl = u8[zi]
        sheet[r * n : (r + 1) * n, c * n : (c + 1) * n, 0] = sl
        sheet[r * n : (r + 1) * n, c * n : (c + 1) * n, 1] = sl
        sheet[r * n : (r + 1) * n, c * n : (c + 1) * n, 2] = sl
        sheet[r * n : (r + 1) * n, c * n : (c + 1) * n, 3] = 255
    write_png_rgba(out_path, sheet)


def bake_atmo(out_dir: str) -> None:
    os.makedirs(out_dir, exist_ok=True)
    # Transmittance 256x64 with Rayleigh, Mie, and Ozone absorption
    w, h = 256, 64
    u = ((np.arange(w, dtype=np.float32) + 0.5) / w)[None, :]
    v = ((np.arange(h, dtype=np.float32) + 0.5) / h)[:, None]
    r_bot, r_top = np.float32(6360.0), np.float32(6460.0)
    H = math.sqrt(r_top * r_top - r_bot * r_bot)
    rho = H * v
    r = np.sqrt(rho * rho + r_bot * r_bot)
    d_min = r_top - r
    d_max = rho + H
    d = d_min + u * (d_max - d_min)
    mu = np.where(d == 0.0, 1.0, (H * H - rho * rho - d * d) / np.maximum(2.0 * r * d, 1e-5))
    mu = np.clip(mu, -1.0, 1.0)

    rayleigh = np.array([5.802e-3, 13.558e-3, 33.1e-3], dtype=np.float32)
    mie_ext = np.float32(4.4e-3)
    ozone = np.array([0.65e-3, 1.881e-3, 0.085e-3], dtype=np.float32)
    od = np.zeros((h, w, 3), dtype=np.float32)
    steps = 40
    dt = d / steps
    for i in range(steps):
        t = (i + 0.5) * dt
        ri = np.sqrt(np.maximum(r * r + t * t + 2.0 * r * mu * t, r_bot * r_bot))
        alt = np.maximum(ri - r_bot, 0.0)
        d_ray = np.exp(-alt / 8.0) * dt
        d_mie = np.exp(-alt / 1.2) * dt
        d_ozo = np.maximum(0.0, 1.0 - np.abs(alt - 25.0) / 15.0) * dt
        for c in range(3):
            od[..., c] += d_ray * rayleigh[c] + d_mie * mie_ext + d_ozo * ozone[c]
    trans = np.exp(-od)
    write_hdr(os.path.join(out_dir, "earthlike_transmittance.hdr"), trans)

    # Multiscatter 32x32 via 32-direction Fibonacci sphere raymarch (20 steps/ray)
    mw, mh = 32, 32
    alt_grid = ((np.arange(mh, dtype=np.float32) + 0.5) / mh)[:, None] * (r_top - r_bot)
    cos_sun = ((np.arange(mw, dtype=np.float32) + 0.5) / mw)[None, :] * 2.0 - 1.0
    r0 = r_bot + alt_grid
    sun_dir_x = np.sqrt(np.maximum(1.0 - cos_sun * cos_sun, 0.0))
    sun_dir_z = cos_sun

    n_dirs = 32
    n_steps = 20
    golden = math.pi * (3.0 - math.sqrt(5.0))
    lum_sum = np.zeros((mh, mw, 3), dtype=np.float32)
    fms_sum = np.zeros((mh, mw, 3), dtype=np.float32)

    for k in range(n_dirs):
        dz = 1.0 - 2.0 * (k + 0.5) / n_dirs
        rad = math.sqrt(max(1.0 - dz * dz, 0.0))
        phi = k * golden
        dx = math.cos(phi) * rad
        dy = math.sin(phi) * rad
        # Ray distance to top or ground
        b = r0 * dz
        disc_top = np.maximum(b * b - (r0 * r0 - r_top * r_top), 0.0)
        t_max = -b + np.sqrt(disc_top)
        dt_r = t_max / n_steps
        cos_theta = dx * sun_dir_x + dz * sun_dir_z
        phase_r = 3.0 / (16.0 * math.pi) * (1.0 + cos_theta * cos_theta)
        phase_m = 1.0 / (4.0 * math.pi) * ((1.0 - 0.64) / np.power(np.maximum(1.64 - 1.6 * cos_theta, 0.05), 1.5))

        ray_od = np.zeros((mh, mw, 3), dtype=np.float32)
        for s in range(n_steps):
            t = (s + 0.5) * dt_r
            rs = np.sqrt(np.maximum(r0 * r0 + t * t + 2.0 * r0 * dz * t, r_bot * r_bot))
            alt_s = np.maximum(rs - r_bot, 0.0)
            sr = np.exp(-alt_s / 8.0) * dt_r
            sm = np.exp(-alt_s / 1.2) * dt_r
            so = np.maximum(0.0, 1.0 - np.abs(alt_s - 25.0) / 15.0) * dt_r
            for c in range(3):
                ray_od[..., c] += sr * rayleigh[c] + sm * mie_ext + so * ozone[c]
            tr = np.exp(-ray_od)
            for c in range(3):
                scat = sr * rayleigh[c] + sm * np.float32(3.996e-3)
                fms_sum[..., c] += tr[..., c] * scat
                lum_sum[..., c] += tr[..., c] * (sr * rayleigh[c] * phase_r + sm * np.float32(3.996e-3) * phase_m)

    inv_n = np.float32(1.0 / n_dirs)
    fms = np.clip(fms_sum * inv_n, 0.0, 0.95)
    ms = (lum_sum * inv_n) / np.maximum(1.0 - fms, 0.05)
    write_hdr(os.path.join(out_dir, "earthlike_multiscatter.hdr"), ms)


def bake_ibl(out_dir: str) -> None:
    os.makedirs(out_dir, exist_ok=True)
    # 1. Generate 128x64 procedural HDR sky environment map
    ew, eh = 128, 64
    u = ((np.arange(ew, dtype=np.float32) + 0.5) / ew)[None, :]
    v = ((np.arange(eh, dtype=np.float32) + 0.5) / eh)[:, None]
    theta = v * np.pi
    phi = u * 2.0 * np.pi
    sin_t = np.sin(theta)
    dx = sin_t * np.cos(phi)
    dy = np.cos(theta)
    dz = sin_t * np.sin(phi)
    sun_dot = np.maximum(dx * 0.577 + dy * 0.577 + dz * 0.577, 0.0)
    env = np.zeros((eh, ew, 3), dtype=np.float32)
    env[..., 0] = 0.05 + 0.18 * np.maximum(dy, 0.0) + 4.0 * (sun_dot ** 16)
    env[..., 1] = 0.07 + 0.25 * np.maximum(dy, 0.0) + 3.5 * (sun_dot ** 16)
    env[..., 2] = 0.16 + 0.45 * np.maximum(dy, 0.0) + 2.8 * (sun_dot ** 16)

    # 2. Project L2 Spherical Harmonics (9 bands) and evaluate 32x16 irradiance
    domega = (2.0 * np.pi / ew) * (np.pi / eh) * sin_t
    basis = [
        np.full_like(dx, 0.282095),
        0.488603 * dy,
        0.488603 * dz,
        0.488603 * dx,
        1.092548 * dx * dy,
        1.092548 * dy * dz,
        0.315392 * (3.0 * dz * dz - 1.0),
        1.092548 * dx * dz,
        0.546274 * (dx * dx - dy * dy),
    ]
    sh = [np.sum(env * (b[..., None] * domega[..., None]), axis=(0, 1)) for b in basis]
    iw, ih = 32, 16
    iu = ((np.arange(iw, dtype=np.float32) + 0.5) / iw)[None, :]
    iv = ((np.arange(ih, dtype=np.float32) + 0.5) / ih)[:, None]
    it = iv * np.pi
    ip = iu * 2.0 * np.pi
    idx = np.sin(it) * np.cos(ip)
    idy = np.cos(it)
    idz = np.sin(it) * np.sin(ip)
    irrad_b = [
        np.full_like(idx, 0.282095 * math.pi),
        0.488603 * idy * (2.0 * math.pi / 3.0),
        0.488603 * idz * (2.0 * math.pi / 3.0),
        0.488603 * idx * (2.0 * math.pi / 3.0),
        1.092548 * idx * idy * (math.pi / 4.0),
        1.092548 * idy * idz * (math.pi / 4.0),
        0.315392 * (3.0 * idz * idz - 1.0) * (math.pi / 4.0),
        1.092548 * idx * idz * (math.pi / 4.0),
        0.546274 * (idx * idx - idy * idy) * (math.pi / 4.0),
    ]
    irrad = np.zeros((ih, iw, 3), dtype=np.float32)
    for b, coeff in zip(irrad_b, sh):
        irrad += b[..., None] * coeff[None, None, :]
    write_hdr(os.path.join(out_dir, "deep_space_irradiance.hdr"), np.maximum(irrad, 0.0))

    # 3. Importance-sampled GGX radiance 64x32 (64 samples/texel)
    rw, rh = 64, 32
    ru = ((np.arange(rw, dtype=np.float32) + 0.5) / rw)[None, :]
    rv = ((np.arange(rh, dtype=np.float32) + 0.5) / rh)[:, None]
    rt = rv * np.pi
    rp = ru * 2.0 * np.pi
    nx = np.sin(rt) * np.cos(rp)
    ny = np.cos(rt)
    nz = np.sin(rt) * np.sin(rp)
    rad_out = np.zeros((rh, rw, 3), dtype=np.float32)
    w_sum = np.zeros((rh, rw, 1), dtype=np.float32)
    a2_rad = np.float32(0.0625)
    n_ggx = 64
    for i in range(n_ggx):
        xi1 = (i + 0.5) / n_ggx
        xi2 = ((i * 2654435761) & 0xFFFF) / 65536.0
        sphi = 2.0 * math.pi * xi1
        ct = math.sqrt((1.0 - xi2) / (1.0 + (a2_rad - 1.0) * xi2))
        st = math.sqrt(max(1.0 - ct * ct, 0.0))
        lx = math.cos(sphi) * st
        ly = math.sin(sphi) * st
        lz = ct
        # Tangent frame around N
        up_x, up_y, up_z = 0.0, 1.0, 0.0
        tx = up_y * nz - up_z * ny
        ty = up_z * nx - up_x * nz
        tz = up_x * ny - up_y * nx
        tlen = np.maximum(np.sqrt(tx * tx + ty * ty + tz * tz), 1e-4)
        tx /= tlen
        ty /= tlen
        tz /= tlen
        bx = ny * tz - nz * ty
        by = nz * tx - nx * tz
        bz = nx * ty - ny * tx
        sx = tx * lx + bx * ly + nx * lz
        sy = ty * lx + by * ly + ny * lz
        sz = tz * lx + bz * ly + nz * lz
        ndotl = np.maximum(sx * nx + sy * ny + sz * nz, 0.0)
        su = np.clip(((np.arctan2(sz, sx) / (2.0 * np.pi)) % 1.0) * ew, 0, ew - 1).astype(np.int32)
        sv = np.clip((np.arccos(np.clip(sy, -1.0, 1.0)) / np.pi) * eh, 0, eh - 1).astype(np.int32)
        rad_out += env[sv, su] * ndotl[..., None]
        w_sum += ndotl[..., None]
    rad_out /= np.maximum(w_sum, 1e-4)
    write_hdr(os.path.join(out_dir, "deep_space_radiance.hdr"), rad_out)

    # 4. Split-sum GGX BRDF LUT 128x128 (64 samples)
    bs = 128
    ndotv = np.maximum((np.arange(bs, dtype=np.float32) + 0.5) / bs, 1e-3)[None, :]
    rough = np.maximum((np.arange(bs, dtype=np.float32) + 0.5) / bs, 1e-3)[:, None]
    a2 = (rough * rough) ** 2
    vx = np.sqrt(1.0 - ndotv * ndotv)
    vz = ndotv
    scale = np.zeros((bs, bs), dtype=np.float32)
    bias = np.zeros((bs, bs), dtype=np.float32)
    n_samples = 64
    for i in range(n_samples):
        xi1 = (i + 0.5) / n_samples
        xi2 = ((i * 2654435761) & 0xFFFF) / 65536.0
        phi_s = 2.0 * np.pi * xi1
        cos_theta = np.sqrt((1.0 - xi2) / (1.0 + (a2 - 1.0) * xi2))
        sin_theta = np.sqrt(np.maximum(1.0 - cos_theta * cos_theta, 0.0))
        hx = math.cos(phi_s) * sin_theta
        hy = math.sin(phi_s) * sin_theta
        hz = cos_theta
        vdoth = np.maximum(vx * hx + vz * hz, 0.0)
        lz = 2.0 * vdoth * hz - vz
        ndotl = np.maximum(lz, 0.0)
        ndoth = np.maximum(hz, 1e-4)
        k = (rough * rough) * 0.5
        gv = ndotv / (ndotv * (1.0 - k) + k)
        gl = ndotl / (ndotl * (1.0 - k) + k)
        g_vis = np.where(ndotl > 0.0, (gv * gl * vdoth) / np.maximum(ndoth * ndotv, 1e-4), 0.0)
        fc = (1.0 - vdoth) ** 5
        scale += (1.0 - fc) * g_vis
        bias += fc * g_vis
    brdf = np.stack([scale / n_samples, bias / n_samples, np.zeros_like(scale)], axis=2)
    write_hdr(os.path.join(out_dir, "brdf_lut.hdr"), brdf)


def bake_lut(out_path: str, size: int = 32) -> None:
    lin = np.arange(size, dtype=np.float32) / (size - 1.0)
    # 3d_strip: width = size*size, height = size
    g, b, r = np.meshgrid(lin, lin, lin, indexing="ij")
    # Reshape to (size, size*size)
    r2 = r.transpose(0, 1, 2).reshape(size, size * size)
    g2 = g.transpose(0, 1, 2).reshape(size, size * size)
    b2 = b.transpose(0, 1, 2).reshape(size, size * size)
    # ACES-like filmic curve
    def aces(x):
        return np.clip((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0.0, 1.0)

    rgba = np.stack([aces(r2), aces(g2), aces(b2), np.ones_like(r2)], axis=2)
    write_png_rgba(out_path, np.clip(rgba * 255.0 + 0.5, 0, 255).astype(np.uint8))


def main() -> None:
    cmd = sys.argv[1]
    out = sys.argv[2]
    if cmd == "bake2d":
        bake_2d(out, int(sys.argv[3]) if len(sys.argv) > 3 else 512)
    elif cmd == "bake3d":
        bake_3d(out, int(sys.argv[3]) if len(sys.argv) > 3 else 64)
    elif cmd == "atmo":
        bake_atmo(out)
    elif cmd == "ibl":
        bake_ibl(out)
    elif cmd == "lut":
        bake_lut(out, int(sys.argv[3]) if len(sys.argv) > 3 else 32)
    else:
        raise ValueError(f"Unknown mode {cmd}")


if __name__ == "__main__":
    main()
