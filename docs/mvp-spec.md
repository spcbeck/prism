# `space-game` Shader & Baker Benchmark + `prism` MVP Specification

> [!NOTE]
> **Role in the Geode Suite:** `prism` is the 5th Crystal shard alongside [`facet`](https://github.com/spcbeck/facet) (3D/glTF), [`luster`](https://github.com/spcbeck/luster) (PBR/HDR skyboxes), [`chime`](https://github.com/spcbeck/chime) (audio), and [`strata`](https://github.com/spcbeck/strata) (2D sprites/atlases). It brings **offline procedural/atmospheric baking** and **shader optimization + GPU budget gating** into [`geode`](file:///Users/spbeck/repos/geode/README.md).

---

## Part 1: `space-game` Shader & Runtime Baker Benchmark

All metrics below were measured directly across `/Users/spbeck/repos/space-game/core/shaders/` and `/Users/spbeck/repos/space-game/core/systems/rendering/bakers/`.

### 1.1 Inventory Totals

| Metric | Measured Value | Impact / Implication |
| :--- | :--- | :--- |
| **`.gdshader` files** | **45 files** (**4,716 lines**, **171.6 KB**) | Growing shader surface with no `.gdshaderinc` sharing or CI gates |
| **Compute `.glsl` files** | **12 files** (**1,637 lines**) | Run via Godot `RenderingDevice` at startup or sector load |
| **GDScript runtime bakers** | **5 classes** under `core/systems/rendering/bakers/` | Guarded against `--headless` and Compatibility renderer (`RD == null`) |
| **Shaders with `use_baked_*` flags** | **17 / 45 shaders (38%)** — **2,427 lines (86.9 KB)** | Runtime `if (use_baked_*)` branches + full procedural fallbacks kept live in every shader |
| **Duplicated noise/hash/FBM helpers** | **65 functions** across `.gdshader` files | Zero `#include` deduplication across shaders |
| **Control-flow & pass hazards** | **27 `for` loops**, **7 `screen`/`depth` texture shaders**, **13 `discard` shaders** | High mobile TBDR cost on `release-ios` (`renderer/rendering_method.mobile="mobile"`) |
| **Local Godot toolchain** | `/opt/homebrew/bin/godot` (`4.7.2.stable.official`) | Available for optional headless shader compile verification |
| **Target profiles in [`geode.yml`](file:///Users/spbeck/repos/space-game/geode.yml)** | `dev`, `release`, `release-desktop` (BC7), `release-ios` (ASTC) | Shaders currently ship identically across desktop and iOS |

### 1.2 Runtime Compute Bakers: VRAM & Startup Audit

The 5 GDScript bakers split cleanly into **100% static/seedless startup textures** (prime offline migration targets) and **parameterized per-sector/per-planet cubemaps** (hybrid targets).

#### A. Static / Seedless Startup Bakes (8 Textures — Immediate v0.1 Offline Targets)

All 8 textures below have **zero runtime seed variation**: every launch recomputes the exact same pixels on the GPU into uncompressed `RGBA8` textures (with full mip chains for 2D atlases).

| Baker & Compute Shader | Resident Textures | Uncompressed Resident VRAM | Scratch Pool Overhead | Offline BC7 (`release-desktop`) | Offline ASTC (`release-ios`) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| [`shared_surface_baker.gd`](file:///Users/spbeck/repos/space-game/core/systems/rendering/bakers/shared_surface_baker.gd) + [`shared_surface_bake.glsl`](file:///Users/spbeck/repos/space-game/core/shaders/compute/shared_surface_bake.glsl) | `vfx_noise_tex` (`512²` + 10 mips)<br>`hyperspace_tex` (`512²` + 10 mips)<br>`molten_crust_tex` (`512²` + 10 mips)<br>`micro_detail_tex` (`256²` + 9 mips) | **4.33 MB** | +1.67 MB | **~1.08 MB** (4× smaller) | **~0.48–1.08 MB** (4–9× smaller) |
| [`cloud_texture_baker.gd`](file:///Users/spbeck/repos/space-game/core/systems/rendering/bakers/cloud_texture_baker.gd) + [`cloud_atlas_bake.glsl`](file:///Users/spbeck/repos/space-game/core/shaders/compute/cloud_atlas_bake.glsl) | `shape_texture` (`512²` + 10 mips)<br>`lighting_texture` (`512²` + 10 mips) | **2.67 MB** | +1.33 MB | **~0.67 MB** (4× smaller) | **~0.30–0.67 MB** (4–9× smaller) |
| [`nebula_volume_baker.gd`](file:///Users/spbeck/repos/space-game/core/systems/rendering/bakers/nebula_volume_baker.gd) + [`nebula_volume_bake.glsl`](file:///Users/spbeck/repos/space-game/core/shaders/compute/nebula_volume_bake.glsl) | `nebula_vol_tex` (`64³` 3D RGBA8) | **1.00 MB** | — | **~0.25 MB** at `64³`<br>*(or **2.00 MB** upgraded to `128³`)* | **~0.25 MB** at `64³`<br>*(or **0.89–2.00 MB** at `128³`)* |
| [`planet_texture_baker.gd`](file:///Users/spbeck/repos/space-game/core/systems/rendering/bakers/planet_texture_baker.gd) + [`planet_detail_bake.glsl`](file:///Users/spbeck/repos/space-game/core/shaders/compute/planet_detail_bake.glsl) | Static micro-detail (`512²` + 10 mips) | **1.33 MB** | +1.33 MB | **~0.33 MB** (4× smaller) | **~0.15–0.33 MB** (4–9× smaller) |
| **Static Startup Subtotal** | **8 static textures** | **9.33 MB** | **~4.33 MB** | **~2.33 MB** (or **4.08 MB** w/ `128³` nebula) | **~1.18–2.33 MB** |

> [!TIP]
> Moving these 8 static bakes offline eliminates **4 startup `RenderingDevice` compute pipelines**, saves **~7 MB of resident VRAM** (or lets `nebula_vol_tex` jump **8× in voxel count** from `64³` to `128³` while still using less VRAM than today), removes startup hitches on iOS, and unlocks identical visuals on Compatibility/headless backends.

#### B. Parameterized Per-Sector / Per-Planet Bakes (Hybrid Offline + Runtime)

| Baker & Compute Shader | Resident Output | Uncompressed VRAM / Instance | Scratch Overhead | Offline Opportunity |
| :--- | :--- | :--- | :--- | :--- |
| [`sky_texture_baker.gd`](file:///Users/spbeck/repos/space-game/core/systems/rendering/bakers/sky_texture_baker.gd) + [`sky_cubemap_bake.glsl`](file:///Users/spbeck/repos/space-game/core/shaders/compute/sky_cubemap_bake.glsl) | `1024² × 6` `RGBA16F` + mips | **64.0 MB** per sky | +10.7 MB | Pre-bake fixed campaign sectors (`core-sandbox`, `star-wars-gcw`) into `.ktx2`; cap `release-ios` at `512²` (**16.0 MB** uncompressed / **~4.0 MB** compressed) |
| [`planet_texture_baker.gd`](file:///Users/spbeck/repos/space-game/core/systems/rendering/bakers/planet_texture_baker.gd) + [`planet_cubemap_bake.glsl`](file:///Users/spbeck/repos/space-game/core/shaders/compute/planet_cubemap_bake.glsl) (508 lines) | `albedo` + `relief` (`1024² × 6` `RGBA8` + mips) | **64.0 MB** per planet | +21.3 MB | Pre-bake named story/campaign planets to BC7 (**~16.0 MB** desktop) or `512²` ASTC (**~4.0 MB** iOS); keep runtime baker only for procedural skirmish planets |

### 1.3 Top Shader Hotspots Ranked by Visual + Performance ROI

| Rank | Shader | Measured Profile | Bottleneck & Visual Ceiling | `prism` Optimization |
| :---: | :--- | :--- | :--- | :--- |
| **1** | [`planet_atmosphere.gdshader`](file:///Users/spbeck/repos/space-game/core/shaders/planet_atmosphere.gdshader) | 153 lines, 8 `instance uniform`, `hint_depth_texture`, 2 nested loops (`VIEW_STEPS=8` × `SUN_STEPS=4`) | **32 raymarch steps/pixel** + approximated cylindrical shadow & ad-hoc `sunset_tint` mix | Precompute **256×64 Transmittance LUT** + **32×32 Multi-Scattering LUT** (`RGBA16F`, ~72 KB total) via `prism.atmo` -> eliminates inner `SUN_STEPS` loop (**4× fewer steps**) + adds true Bruneton/Hillaire twilight & ozone scattering |
| **2** | [`volumetric_nebula_raymarch.gdshader`](file:///Users/spbeck/repos/space-game/core/shaders/volumetric_nebula_raymarch.gdshader) | 207 lines, 4 `instance uniform`, `sampler3D`, 8 `varying`, 4 `discard`, `STEPS=18`, 4 flash lights | Up to **72 3D texture taps/pixel** (`STEPS=18` × 2 `sample_density` × 2 taps), evaluates `if (use_baked_vol_tex)` **36×/pixel**, limited to `64³` volume | Bake `128³` `CompressedTexture3D` via `prism.bake`, fold `use_baked_vol_tex = true` to strip `fallback_noise3`, set `STEPS=12` on `release-ios` vs `20` on `release-desktop` |
| **3** | [`space_cloud_puff.gdshader`](file:///Users/spbeck/repos/space-game/core/shaders/space_cloud_puff.gdshader) | 272 lines (9.6 KB), 9 `varying`, 5 `discard`, 3 loops (up to 5 octaves), `hint_depth_texture`, `use_baked_cloud_tex` | 4 fallback noise functions (~100+ lines) kept compiled; 5 `discard` paths hurt mobile TBDR early-Z | Strip procedural fallbacks (`use_baked_cloud_tex = true`), audit mobile `discard` & varying count, enrich offline cloud shape/cavity atlas |
| **4** | [`planet_surface.gdshader`](file:///Users/spbeck/repos/space-game/core/shaders/planet_surface.gdshader) | **515 lines (20.3 KB)**, 7 `instance uniform`, 28 uniforms, 9 samplers, 6 loops (max 4), 5 noise helpers | Largest shader in codebase; inline noise duplication and high register pressure | Extract shared noise/triplanar helpers to `.gdshaderinc`; enforce sampler/loop budgets per profile |
| **5** | [`hull_fracture_wreck.gdshader`](file:///Users/spbeck/repos/space-game/core/shaders/hull_fracture_wreck.gdshader) + **13 other `use_baked_*` shaders** | `hull_fracture_wreck`: 193 lines, **11/16 `instance uniform`** (69% of Godot 4's 16-slot limit), 6 `discard`<br>Group total: 17 shaders, 2,427 lines | `use_baked_*` fallback branches (`hull_pbr_matte`, `molten_*`, `hyperspace_*`, `anomaly_vortex`, `cockpit_*`, `explosion_puff`, `debris_chunk`, `reentry_plasma`, `space_sky`) inflate shader length and compile time | Compile-time `specialize_uniforms` folding strips ~40–50% of fallback code + eliminates 65 duplicated helpers; `prism.shader check` warns before hitting the 16 `instance uniform` ceiling |
| **6** | [`optical_lens_post.gdshader`](file:///Users/spbeck/repos/space-game/core/shaders/optical_lens_post.gdshader), [`gravitational_lens.gdshader`](file:///Users/spbeck/repos/space-game/core/shaders/gravitational_lens.gdshader), [`shockwave_refract.gdshader`](file:///Users/spbeck/repos/space-game/core/shaders/shockwave_refract.gdshader) | `hint_screen_texture` shaders (3 full-screen/refraction passes) | Screen-copy bandwidth + runtime `if (halation_strength > 0.001)` / `if (solar_glow_strength > 0.001)` branches even when `hdr_halation_pass*.glsl` handles them | Flag mobile screen-copy passes in `geode check`; profile-strip unused halation/solar fallback branches; add optional Phase 2 3D filmic color-grading LUT |

---

## Part 2: `prism` MVP Specification

### 2.1 Repository, Dependencies & Ecosystem Alignment

* **Repo location:** `/Users/spbeck/repos/prism` (`github: spcbeck/prism`, Crystal `>= 1.14.0`, MIT license).
* **Binary install:** `~/.local/bin/prism -> /Users/spbeck/repos/prism/bin/prism`.
* **Zero C dependencies:** Reuses `luster` (`github: spcbeck/luster`) in-memory (`Luster::Image`, `Luster.encode`, `Luster.encode_gpu_container`) for `Float32` linear buffers, 8/16-bit PNG, `.hdr`, and `KTX2` (`RGBA8` / `RGBA16F` / `RGBA32F`).
* **Geode co-development wiring:**
  * Add `prism` to [`shard.yml`](file:///Users/spbeck/repos/geode/shard.yml) and [`shard.override.yml`](file:///Users/spbeck/repos/geode/shard.override.yml) (`path: ../prism`).
  * Register `prism.bake`, `prism.atmo`, and `prism.shader` in [`Providers::Registry`](file:///Users/spbeck/repos/geode/src/geode/providers/registry.cr) via `Geode.default_registry`.
  * Enforce Godot 4 `.import` rules (`texture_3d`, uncompressed `RGBA16F` LUTs, VRAM-compressed 2D maps) in [`Targets::Godot4`](file:///Users/spbeck/repos/geode/src/geode/targets/godot4.cr).

### 2.2 Zero-C-Dependency BC7 / ASTC Strategy for Godot 4

Because `luster` encodes lossless PNG, HDR, and uncompressed/ZLIB KTX2 in pure Crystal without native C GPU block encoders:

1. **2D procedural maps (`prism.bake`):** Emit lossless 8-bit (or 16-bit) PNGs -> Godot 4's `.import` (`compress/mode=2` VRAM Compressed) automatically compiles **BC7** on `release-desktop` and **ASTC** on `release-ios`.
2. **3D noise volumes (`prism.bake`):** Emit **tiled 2D slice-sheet PNGs** (e.g., `8×8` slices = `512×512` for `64³`; `16×8` slices = `2048×1024` for `128³`) alongside an enforced Godot 4 `.import` (`importer="texture_3d"`, `slices/horizontal`, `slices/vertical`, `compress/mode=2`) -> Godot 4 imports them natively as `CompressedTexture3D` (**BC7** desktop / **ASTC** iOS).
3. **Physical atmosphere LUTs (`prism.atmo`):** Emit `RGBA16F` `.hdr` or `.ktx2` with lossless HDR `.import` settings (`compress/mode=0`, `compress/hdr_compression=0`, `mipmaps/generate=false`) so 16-bit float precision is never quantized by VRAM block compression.
4. *(Future `target: web` / non-Godot)*: Extend `Luster::Codec::KTX2` with `pixel_depth > 0` for native 3D KTX2 containers.

### 2.3 Geode DAG & Pipeline Architecture

```mermaid
flowchart LR
  R1["Bake Recipes (*.prism.yml)"] --> W1A["Wave 1: prism.bake (2D PNGs + 3D Slice-Sheet PNGs)"]
  R2["Atmosphere Specs (*.atmo.yml)"] --> W1B["Wave 1: prism.atmo (Transmittance & Multi-Scatter RGBA16F LUTs + .gdshaderinc)"]
  S1["Source Shaders (*.gdshader + *.gdshaderinc)"] --> W2["Wave 2: prism.shader (Bundle Includes, Fold use_baked_*, Emit Profile Variants)"]
  W1A --> W2
  W1B --> W2
  W2 --> T["Targets::Godot4 (Enforce texture_3d / LUT / VRAM .import rules)"]
  T --> G["geode check & geode diff (Static GPU Budgets + Shader Cost Deltas)"]
```

### 2.4 Geode Providers Specification

Each provider implements [`Geode::Provider`](file:///Users/spbeck/repos/geode/src/geode/providers/base.cr) (`discover`, `fingerprint`, `cook`, `check`, `inspect`, `known_option_keys`, `known_budget_keys`).

#### 1. `prism.bake` — Offline Procedural 2D & 3D Texture Baker
* **Default `match`:** `["**/*.prism.yml"]`
* **Multi-core execution:** Tile/slice parallel evaluation across Crystal workers (`-Dexecution_context`).
* **Built-in periodic/tileable generators:**
  * `perlin2`, `perlin3`, `value2`, `value3` (periodic gradient & value noise, FBM octaves)
  * `worley2`, `worley3` (`f1`, `f2`, `f2_minus_f1` cellular distances)
  * `ridged_fbm2`, `curl_filament3` (domain-warped nebula filaments)
  * `hyperspace_fibers` (cylindrical warp + directional streaks + rift arcs)
  * `micro_brush` (anisotropic brushed grain + micro-scratches)
  * Derived operators: `normal_xy` (tangent-space normal X/Y from scalar height), `grad_xy`, `cavity`, `remap`, `smoothstep`, `mix`
* **Recipe schema (`*.prism.yml`):**
  * `dimensions`: `[512, 512]` or `[128, 128, 128]`
  * `format`: `png` | `png16` | `ktx2` | `hdr`
  * `slice_layout`: `[16, 8]` (for 3D slice-sheet PNGs)
  * `channels`: `{ r: ..., g: ..., b: ..., a: ... }` or `preset: vfx_noise | hyperspace | molten_crust | micro_detail | cloud_shape | cloud_lighting | nebula_volume | planet_detail`
* **Options:** `format`, `scale`, `slice_layout`, `bit_depth`, `emit_godot_import`, `preset_overrides`
* **Budgets:** `max_size`, `max_depth`, `max_vram`, `vram_format`, `require_pot`, `strict`

#### 2. `prism.atmo` — Physical Atmosphere LUT Precomputer
* **Default `match`:** `["**/*.atmo.yml"]`
* **Physics model:** Bruneton / Hillaire planetary atmosphere integration:
  * **Transmittance LUT** (`256×64`, `RGBA16F`): optical depth integral along `(r, mu)` for Rayleigh + Mie + Ozone absorption.
  * **Multi-Scattering LUT** (`32×32`, `RGBA16F`): isotropic second-order+ bounce factor across altitude `h` and solar zenith `cos_theta`.
  * **Optional Aerial Perspective LUT** (`32×32×32` slice-sheet or `RGBA16F` `.ktx2`) for orbital-to-surface transitions.
* **Recipe parameters:** `planet_radius_km`, `atmosphere_height_km`, `rayleigh_scattering`, `rayleigh_scale_height_km`, `mie_scattering`, `mie_extinction`, `mie_scale_height_km`, `mie_g`, `ozone_absorption`, `ozone_center_km`, `ozone_width_km`, `ground_albedo`.
* **Outputs:** `<stem>_transmittance.hdr` (or `.ktx2`), `<stem>_multiscatter.hdr`, plus optional `<stem>_atmo.gdshaderinc` containing exact matching UV mapping (`atmo_uv_to_rmu`, `sample_transmittance`, `sample_multiscatter`) so shader math and LUT parameterization never drift.
* **Options:** `format` (`hdr` | `ktx2`), `transmittance_size`, `multiscatter_size`, `emit_gdshaderinc`, `include_output_dir`
* **Budgets:** `max_vram`, `max_file_size`, `strict`

#### 3. `prism.shader` — Shader Cooking, Dead-Branch Stripping & Static GPU Budgets
* **Default `match`:** `["**/*.gdshader", "**/*.glsl"]`
* **Cook transforms (AST/token-aware `.gdshader` preprocessor):**
  * `#include` resolution & bundling from `include_paths` (deduplicating the 65 inline noise/dither/scattering helpers).
  * Profile `#define` injection (`defines: { NEBULA_STEPS: 12 }`).
  * **Compile-time uniform specialization (`specialize_uniforms`):** e.g., `use_baked_vfx_tex: true`, `use_baked_vol_tex: true`, `use_baked_cloud_tex: true`, `use_baked_micro_tex: true`, `use_baked_molten_tex: true`, `use_baked_hyperspace_tex: true`. Folds constant `if (flag)` / `if (!flag)` / `flag ? a : b` expressions, removes the folded `uniform bool`, and runs **reachability tree-shaking** on local helper functions (automatically stripping now-unreachable `fbm`/`noise3d` fallbacks).
  * Optional `minify: true` (strips comments and redundant whitespace while preserving `shader_type`, `render_mode`, and uniform hints).
* **Check diagnostics (CI guardrails):**
  * `max_instance_uniforms` (Godot 4 hard cap: **16**; default warn `12`, error `16`)
  * `max_uniforms`, `max_samplers`, `max_sampler3d_taps`, `max_varyings`
  * `max_loop_iterations`, `max_nested_loop_product` (catches `VIEW_STEPS × SUN_STEPS` explosions)
  * `max_discards`, `warn_discard_on_mobile`, `warn_screen_texture_on_mobile`
  * `forbid_runtime_baked_branch` (flags unspecialized `use_baked_*` branches in release profiles)
  * `forbid_duplicate_helpers` (flags identical/near-identical `hash`/`noise`/`fbm` functions across shaders)
  * `check_uniform_bindings` (optional cross-check against `.gd` `set_shader_parameter` and `.tres` `shader_parameter/` names)
  * `verify_compile`: `none` | `godot` (runs `godot --headless` script/shader validation when `/opt/homebrew/bin/godot` is available)
* **Inspect / Diff telemetry (`Geode::Core::AssetRecord`):**
  * Emits `category: "shader"`, `disk_bytes`, and `meta` keys (`lines`, `shader_type`, `uniforms`, `instance_uniforms`, `samplers`, `loops`, `max_nested_loop`, `discards`, `varyings`, `screen_depth_deps`), enabling `geode diff` to track shader bloat and instruction regressions across PRs.

#### Phase 2 Extension (Post-MVP)
* **`prism.lut`:** `.cube` parser + analytical ACES/AgX/filmic 3D color-grading LUT strip baker (`256×16` / `1024×32` PNG) for Godot `Environment.adjustment_lut`.
* **Hybrid campaign skybox/planet baker:** Bridge `prism.bake` scalar/height fields with [`luster.sky`](file:///Users/spbeck/repos/geode/src/geode/providers/luster_sky.cr) to pre-bake named campaign sector skyboxes and planet cubemaps into `.ktx2`.

### 2.5 Standalone CLI & Library Surface

```sh
# Bake 2D/3D procedural textures from *.prism.yml recipes
prism bake recipes/ --out assets/baked/ --jobs 8

# Precompute physical atmosphere LUTs + matching .gdshaderinc helper
prism atmo recipes/atmo/earthlike.atmo.yml --out assets/atmo/ --emit-include core/shaders/include/

# Preprocess, fold use_baked_* branches, and strip dead fallback helpers
prism shader cook core/shaders/ -o build/shaders/ \
  --include core/shaders/include \
  --specialize use_baked_vfx_tex=true,use_baked_vol_tex=true \
  --define NEBULA_STEPS=12

# Static GPU budget & compatibility audit (exit code 2 on violation, 0 on pass)
prism check core/shaders/ --target godot4 --profile mobile --max-instance-uniforms 12 --json

# Inventory telemetry snapshot
prism inspect core/shaders/ --json
```

### 2.6 Example `geode.yml` Integration (`space-game`)

```yaml
pipelines:
  - name: baked_static_textures
    provider: prism.bake
    tags: [core, shaders]
    source: assets_src/prism/bakes
    output: core/assets/textures/baked
    options:
      format: png
      emit_godot_import: true

  - name: planet_atmo_luts
    provider: prism.atmo
    tags: [core, shaders]
    source: assets_src/prism/atmo
    output: core/assets/textures/atmo
    options:
      format: hdr
      emit_gdshaderinc: true
      include_output_dir: core/shaders/include

  - name: core_shaders
    provider: prism.shader
    depends_on: [baked_static_textures, planet_atmo_luts]
    tags: [core, shaders]
    source: core/shaders_src
    output: core/shaders
    options:
      include_paths: [core/shaders/include]
    budgets:
      max_instance_uniforms: 12
      forbid_duplicate_helpers: true

profiles:
  release-desktop:
    providers:
      prism.bake:
        options:
          preset_overrides:
            nebula_volume: { dimensions: [128, 128, 128], slice_layout: [16, 8] }
      prism.shader:
        options:
          defines: { NEBULA_STEPS: 20 }
          specialize_uniforms:
            use_baked_vfx_tex: true
            use_baked_vol_tex: true
            use_baked_cloud_tex: true
            use_baked_micro_tex: true
            use_baked_molten_tex: true
            use_baked_hyperspace_tex: true
        budgets:
          forbid_runtime_baked_branch: true

  release-ios:
    providers:
      prism.bake:
        options:
          preset_overrides:
            nebula_volume: { dimensions: [64, 64, 64], slice_layout: [8, 8] }
      prism.shader:
        options:
          defines: { NEBULA_STEPS: 12 }
          specialize_uniforms:
            use_baked_vfx_tex: true
            use_baked_vol_tex: true
            use_baked_cloud_tex: true
            use_baked_micro_tex: true
            use_baked_molten_tex: true
            use_baked_hyperspace_tex: true
        budgets:
          max_nested_loop_product: 16
          warn_discard_on_mobile: true
          warn_screen_texture_on_mobile: true
          forbid_runtime_baked_branch: true
```

### 2.7 Phased Delivery Roadmap

| Release | Scope | Key Deliverables & `space-game` Milestone |
| :--- | :--- | :--- |
| **v0.1 — MVP Core** | Shard scaffold + `prism.bake` + `prism.shader check/inspect` | Create `/Users/spbeck/repos/prism` depending on `luster`. Implement periodic 2D/3D Perlin/Worley/FBM generators + 3D slice-sheet PNG + `.import` emission. Replace `space-game`'s **8 static startup bakes** (`9.33 MB` uncompressed -> `~2.3 MB` BC7 / `~1.2–2.3 MB` ASTC) and audit all 45 `.gdshader` files in CI. |
| **v0.2 — Atmosphere & Shader Optimizer** | `prism.atmo` + `prism.shader cook` | Implement Bruneton/Hillaire `transmittance_lut` + `multiscatter_lut` + `.gdshaderinc` generation. Upgrade `planet_atmosphere.gdshader` to LUT-driven scattering (4× fewer steps). Implement `#include` bundling, `specialize_uniforms` branch folding, and dead-helper tree-shaking to strip `use_baked_*` fallbacks across 17 shaders. |
| **v0.3 — Deep Geode Integration & Grading** | `geode` wiring + `prism.lut` | Integrate `prism` into `geode` (`shard.yml`, `geode.schema.json`, `Targets::Godot4` `texture_3d`/HDR LUT enforcement, `geode diff` shader deltas). Add `.cube`/filmic 3D LUT strip baking (`prism.lut`) and optional headless Godot compile checks. |
