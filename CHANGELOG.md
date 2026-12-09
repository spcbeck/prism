# Changelog

All notable changes to `prism` are documented in this file.

## [Unreleased]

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
