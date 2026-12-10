# prism

Pure-Crystal shader optimizer, static GPU budget auditor, offline procedural 2D/3D noise & volume baker, and physical atmosphere LUT precomputer targeting **Godot 4**, built as the 5th shard in the [`geode`](https://github.com/spcbeck/geode) asset pipeline suite.

## Features

- **Zero C dependencies** — built directly on [`luster`](https://github.com/spcbeck/luster) using in-memory `Float32` linear/HDR buffers, 8/16-bit PNG, Radiance `.hdr`, and `KTX2` (`RGBA8` / `RGBA16F` / `RGBA32F`).
- **Offline 2D & 3D procedural baking (`prism bake`)** — multi-core (`-Dexecution_context`) periodic Perlin, Value, Worley, ridged FBM, analytic divergence-free 3D curl noise (`curl3_*`, `fbm_curl3_*`, and the `128³` `nebula_curl` preset), curl-filament, brushed micro-grain, and crater height/normal generation. Exports 3D volumes as tiled 2D slice-sheet PNGs with Godot 4 `3d_texture` `.import` sidecars for native BC7 (desktop) and ASTC (iOS) `CompressedTexture3D` compression.
- **Physical atmosphere LUT precomputation (`prism atmo`)** — Bruneton/Hillaire transmittance (`256x64`) and multi-scattering (`32x32`) LUTs with Rayleigh, Mie, and Ozone absorption plus matching `.gdshaderinc` sampling helpers.
- **Volumetric occlusion & color grading (`prism vol`, `prism lut`, `prism ibl`)** — offline 6-axis / bent-AO 3D volume lighting grids + dual-lobe scatter LUTs, `.cube` / parametric 3D LUT strip converters for Godot 4 `Environment` color correction, and L2 SH sky irradiance / GGX radiance / split-sum BRDF IBL prefiltering.
- **Shader cooking & static/headless GPU budgets (`prism shader cook`, `prism check`, `prism inspect`)** — `#include` bundling, compile-time `use_baked_*` branch folding, unreachable helper tree-shaking, Godot 4 `instance uniform` (cap 16) and nested-loop product checks, headless Godot compiler validation (`--validate-godot`), mobile TBDR advisories, and cross-file duplicate helper detection.

## Installation & Build

```sh
shards install
shards build --release -Dexecution_context
./bin/prism --version
```

For local co-development alongside `../luster`:

```sh
cp shard.override.yml.example shard.override.yml
SHARDS_OVERRIDE=shard.override.yml shards install
SHARDS_OVERRIDE=shard.override.yml crystal spec -Dexecution_context
SHARDS_OVERRIDE=shard.override.yml shards build --release -Dexecution_context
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

## Documentation

- [MVP Benchmark & Specification](docs/mvp-spec.md)
- [Changelog](CHANGELOG.md)
