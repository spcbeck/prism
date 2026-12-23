# Changelog

All notable changes to `prism` are documented in this file.

## [Unreleased]

## [0.6.1] - 2026-12-23

### Changed
* Updated `luster` dependency constraint to `~> 0.15.0`.

## [0.6.0] - 2026-12-22

### Added
* **Mesh-based volumetric voxelization (`Prism::Volume::MeshLoader`, `Voxelizer`, `Baker`, `Recipe`):** Added `source_mesh`, `exclude_materials`, `voxel_padding`, `shell_thickness`, `ray_bias_voxels`, and `wrap_mode` support for baking 3D volumetric textures from mesh geometry.
* **Space sky cubemap emission (`Prism::IBL::Baker`, `Recipe`):** Added `emit_sky_cubemap`, `sky_face_size`, `sky_mips`, `sky_format`, `sky_ktx2_mode`, and `star_density_scale` options.
* **Shader uniform requirement checks (`Prism::Shader::Checker`, `Analyzer`, `Metrics`):** Added `require_uniforms` and `require_global_uniforms` auditing and global uniform tracking.

### Changed
* **Dependencies:** Updated `luster` requirement to `~> 0.13.0`.

## [0.4.0] - 2026-12-10

### Added
* **Volumetric raymarch helpers (`Prism::Volume::Baker`):** Exposed `march_optical_depth` and `march_transmittance` helpers alongside procedural curl3 noise and baker channel post-processing refinements.

### Fixed
* **Dependencies:** Bumped `luster` requirement to `~> 0.8.0`.

## [0.3.0] - 2026-12-09

### Added
* **Explicit normal-map recipe flag (`Prism::Bake::Recipe#normal_map?`):** Added optional `normal_map: Bool` configuration in `bake` recipes so Godot `.import` emission sets `compress/normal_map=1` explicitly instead of hardcoding preset names (`compress/normal_map=0` on packed RGBA presets like `molten_crust`, `micro_detail`, and `planet_detail`).

### Fixed
* **Parallel pool & shader cooking (`Prism::Parallel`, `Prism::Shader::Parser`, `Prism::Shader::Cooker`):** Shared a mutex-guarded `ExecutionContext::Parallel` pool, preserved character-offset parity across multi-byte UTF-8 comments in `strip_comments`, fixed comment-flag matching, `else if` and braceless branch folding, deferred `uniform bool` pruning until after conditional folding, and masked overload headers in `strip_dead_helpers`.
* **Atmosphere & headless Godot validation (`Prism::Atmo::Integrator`, `Prism::Shader::GodotValidator`):** Handled downward surface-start rays (`r <= rp` and `ray_dir.z < 0`) cleanly in `bake_multiscatter`, added random temp-dir stamp suffixes, skipped `.glsl` compute shaders under `Shader` resource validation, and captured process status + line context on failures.
* **Dependencies:** Bumped `luster` requirement to `~> 0.7.1`.

## [0.2.0] - 2026-12-09

### Added
* **`prism.vol` (Offline 3D Volumetric Occlusion, Directional Shadows & Scattering LUTs — `Prism::Volume` / `prism vol`):**
  * Precomputes periodic multi-core Beer-Lambert directional transmittance (`six_axis` 3D slice-sheets) or packed `bent_ao` volumes alongside `128x32` dual-lobe Henyey-Greenstein + Beer-Powder scattering LUTs and `.gdshaderinc` sampling helpers (`prism_vol_sample_six_axis`, `prism_vol_sample_bent_ao`, `prism_vol_sample_scatter_lut`).
* **Analytic Periodic Divergence-Free 3D Curl Noise (`Prism::NoiseMath` / `prism bake`):**
  * Added `periodic_perlin3_grad`, `periodic_curl3`, and `periodic_fbm_curl3` using exact quintic Perlin spatial derivatives.
  * Added built-in `128x128x128` `nebula_curl` 3D preset plus `curl3_x/y/z/mag` and `fbm_curl3_x/y/z/mag` custom channel generators.
* **`prism.lut` (3D & 2D Color Grading LUT Converter — `Prism::Lut` / `prism lut`):**
  * Parses Adobe `.cube` 3D LUTs with domain normalization and trilinear resampling, plus parametric exposure/contrast/saturation/temperature/tint/LGG/split-toning presets (`neutral`, `deep_space_cinema`, `nebula_vibrant`, `amber_frontier`, `crimson_alert`, `glacial_void`).
  * Outputs lossless `3d_strip` / `3d_grid` PNGs with `3d_texture` (`compress/mode=0`, `mipmaps/generate=false`) `.import` sidecars for Godot 4 `Environment.adjustment_color_correction`.
* **`prism.ibl` (Offline Sky IBL Prefiltering — `Prism::IBL` / `prism ibl`):**
  * Projects equirect HDR/procedural space skies into Ramamoorthi-Hanrahan L2 SH irradiance maps (`64x32`), Hammersley GGX prefiltered radiance maps (`128x64` Radiance `.hdr` or 5-mip `RGBA16F` `.ktx2`), 16-bit split-sum GGX BRDF integration LUTs, lossless Godot 4 HDR `.import` rules, and `.gdshaderinc` helpers.
* **Headless Godot 4 Shader Validation (`Prism::Shader::GodotValidator` / `prism check --validate-godot`):**
  * Batched headless Godot 4 `--headless -s` shader compilation pass reporting `shader.godot_compile_error` diagnostics alongside static GPU complexity checks.

## [0.1.1] - 2026-12-09

### Fixed
* Changed generated Godot 4 3D slice-sheet `.import` sidecars in `Prism::Bake::GodotImport` from `importer="texture_3d"` to Godot 4's native `importer="3d_texture"` (`ResourceImporterLayeredTexture`) so `godot --headless --import` natively produces `CompressedTexture3D` (`.ctex3d`).

## [0.1.0] - 2026-12-09

### Added
* Initial `prism` Crystal library and native CLI (`bin/prism`) built on `luster ~> 0.7.0` with zero C dependencies and `-Dexecution_context` parallel support.
* **`prism.bake` (Offline 2D & 3D Procedural Texture Baker):**
  * Deterministic periodic/tileable 2D and 3D Perlin, Value, Worley (`f1`/`f2_minus_f1`), ridged FBM, curl-filament, anisotropic brushed metal, and micro-crater generators (`Prism::Math::Noise`).
  * Built-in presets (`vfx_noise`, `hyperspace`, `molten_crust`, `micro_detail`, `cloud_shape`, `cloud_lighting`, `nebula_volume`, `planet_detail`) plus composable YAML recipes (`*.prism.yml`).
  * 3D volume output as tiled 2D slice-sheet PNGs with optional Godot 4 `.import` sidecars (`importer="texture_3d"`, `CompressedTexture3D`) for native BC7/ASTC compression.
* **`prism.atmo` (Physical Atmosphere LUT Precomputer):**
  * Bruneton/Hillaire transmittance (`256x64`) and isotropic multi-scattering (`32x32`) LUT integrator supporting Rayleigh, Mie, and Ozone absorption (`*.atmo.yml` + `earthlike`, `mars_dust`, `titan_haze`, `gas_giant` presets).
  * Outputs `RGBA16F` `.ktx2` or Radiance `.hdr` textures, lossless HDR Godot 4 `.import` sidecars, and matching `.gdshaderinc` lookup helpers.
* **`prism.shader` (Static Analyzer, GPU Budget Checker & Cooker):**
  * Static `.gdshader`/`.glsl` analyzer extracting `shader_type`, uniforms, `instance uniform` counts, samplers (`sampler3D`), varyings, loop bounds, nested loop products, `discard` counts, `hint_depth_texture`/`hint_screen_texture`, `use_baked_*` flags, and normalized helper SHA-256 fingerprints.
  * CI budget checker (`prism check`) enforcing `max_instance_uniforms` (Godot 4 cap 16), sampler/varying/loop/nested-loop caps, mobile `discard`/`hint_screen_texture` advisories, unspecialized `use_baked_*` checks, and cross-file duplicate helper detection.
  * Shader cooker (`prism shader cook`) performing `#include` bundling, `#define` / `const` specialization, balanced `specialize_uniforms` branch/ternary folding, unreachable helper tree-shaking, and optional comment/whitespace minification.
* Full RSpec-style `crystal spec` suite and `prism init` scaffolding command.
