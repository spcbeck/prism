# prism

Pure-Crystal shader optimizer, static GPU budget auditor, offline procedural 2D/3D noise & volume baker, and physical atmosphere LUT precomputer targeting **Godot 4**, built as the 5th shard in the [`geode`](https://github.com/spcbeck/geode) asset pipeline suite.

## Features

- **Zero C dependencies** — built directly on [`luster`](https://github.com/spcbeck/luster) using in-memory `Float32` linear/HDR buffers, 8/16-bit PNG, Radiance `.hdr`, and `KTX2` (`RGBA8` / `RGBA16F` / `RGBA32F`).
- **Offline 2D & 3D procedural baking (`prism bake`)** — multi-core periodic Perlin, Value, Worley, ridged FBM, analytic divergence-free 3D curl noise (`curl3_*`, `fbm_curl3_*`, and the `128³` `nebula_curl` preset), curl-filament, brushed micro-grain, and crater height/normal generation (`@[TargetFeature]` NEON/AVX2 IBL kernels). Exports 3D volumes as tiled 2D slice-sheet PNGs with Godot 4 `3d_texture` `.import` sidecars for native BC7 (desktop) and ASTC (iOS) `CompressedTexture3D` compression.
- **Physical atmosphere LUT precomputation (`prism atmo`)** — Bruneton/Hillaire transmittance (`256x64`) and multi-scattering (`32x32`) LUTs with Rayleigh, Mie, and Ozone absorption plus matching `.gdshaderinc` sampling helpers.
- **Volumetric occlusion & color grading (`prism vol`, `prism lut`, `prism ibl`)** — offline 6-axis / bent-AO 3D volume lighting grids + dual-lobe scatter LUTs, `.cube` / parametric 3D LUT strip converters for Godot 4 `Environment` color correction, and L2 SH sky irradiance / GGX radiance / split-sum BRDF IBL prefiltering.
- **Shader cooking & static/headless GPU budgets (`prism shader cook`, `prism check`, `prism inspect`)** — `#include` bundling, compile-time `use_baked_*` branch folding, unreachable helper tree-shaking, Godot 4 `instance uniform` (cap 16) and nested-loop product checks, headless Godot compiler validation (`--validate-godot`), mobile TBDR advisories, and cross-file duplicate helper detection.

## Installation & Build

```sh
shards install
shards build --release
./bin/prism --version
```

For local co-development alongside `../luster`:

```sh
cp shard.override.yml.example shard.override.yml
SHARDS_OVERRIDE=shard.override.yml shards install
SHARDS_OVERRIDE=shard.override.yml crystal spec
SHARDS_OVERRIDE=shard.override.yml shards build --release
```

## CLI Commands

Exit codes: `0` on success, `1` on config/runtime error, `2` on check or budget violation.

```sh
# Scaffold starter *.prism.yml and *.atmo.yml recipes
prism init ./assets_src/prism

# Bake a built-in preset or YAML recipe directory
prism bake --preset vfx_noise -o out/ --emit-import
prism bake --preset nebula_volume --size 128x128x128 -o out/ --emit-import --jobs 8
prism bake recipes/bakes.prism.yml -o out/ --json

# Bake physical atmosphere LUTs + .gdshaderinc lookup helper
prism atmo --preset earthlike -o out/atmo/ --emit-include out/include/ --format hdr --emit-import
prism atmo recipes/atmo/earthlike.atmo.yml -o out/atmo/

# Cook & optimize shaders (bundle includes, fold use_baked_* branches, strip dead helpers)
prism shader cook shaders_src/ -o shaders/ \
  --include shaders_src/include \
  --specialize use_baked_vfx_tex=true,use_baked_vol_tex=true \
  --define STEPS=12

# Audit shaders against Godot 4 and mobile GPU budgets
prism check shaders/ --target godot4 --profile mobile --forbid-baked-branch --forbid-duplicate-helpers --json

# Inspect shader metrics across a directory
prism inspect shaders/ --json
```

## Benchmarks & Ecosystem Comparison

Measured on macOS (`Darwin 25.6.0 arm64`, Apple M5 10 cores, median of 5 timed runs after 1 warmup) against headless `Godot 4.8` (`FastNoiseLite`), `glslangValidator` 16.7.0 (Khronos C++), and `Python 3.13 + NumPy 2.5.5`:

| Workload | `prism` | Competitor Baseline(s) | Result |
| :--- | ---: | :--- | :--- |
| **2D Noise Bake** (`512×512` RGBA8 PNG) | **50.5 ms** (`-j 10`, `10.0 MB` RSS) | `Python + NumPy`: 144.1 ms (`75.8 MB`) · `Godot 4.8` headless: 334.1 ms (`362.7 MB`) | **2.9×** faster than NumPy, **6.6×** faster than Godot (**36.3× lower RSS**) |
| **3D Volume Noise** (`64³` → `512²` slice-sheet PNG) | **41.2 ms** (`-j 10`, `9.9 MB` RSS) | `Python + NumPy`: 105.6 ms (`79.8 MB`) · `Godot 4.8` headless: 330.3 ms (`362.9 MB`) | **2.6×** faster than NumPy, **8.0×** faster than Godot |
| **Physical Atmosphere LUTs** (`earthlike`: `256×64` + `32²` 32-dir `.hdr`) | **17.1 ms** (`6.0 MB` RSS) | `Python + NumPy` raymarch + `.hdr`: 70.0 ms (`33.2 MB`) | **4.1× faster**, **5.5× lower RSS** |
| **Sky IBL + BRDF LUT** (`deep_space` L2 SH + GGX + BRDF) | **24.6 ms** (`7.1 MB` RSS) | `Python + NumPy`: 55.4 ms (`33.7 MB`) | **2.3× faster**, **4.7× lower RSS** |
| **3D Color LUT** (`32³` strip PNG) | **7.2 ms** (`6.5 MB` RSS) | `Python + NumPy`: 43.0 ms (`33.2 MB`) | **6.0× faster**, **5.1× lower RSS** |
| **Shader Cook + Audit** (`40` shaders, `2,110` `.gdshader` lines + `3` `.gdshaderinc`) | **25.3 ms** cook (**71.8 KB** out)<br>**16.5 ms** `prism check` | `Python regex prep` (no strip): 21.3 ms (**142.7 KB** out) · `glslangValidator` batch (`40` `.frag`): 99.0 ms | **2.0× smaller cooked shaders** via dead-branch/helper stripping; **6.0× faster** check than `glslangValidator` |

See [`benchmarks/README.md`](benchmarks/README.md) for the cross-ecosystem feature matrix, full P1–P6 tables, fairness disclosures, and reproduction steps.

## Documentation

- [MVP Benchmark & Specification](docs/mvp-spec.md)
- [Changelog](CHANGELOG.md)
