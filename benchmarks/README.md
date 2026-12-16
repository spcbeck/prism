# `prism` Cross-Ecosystem Comparison & Benchmarks

This directory contains a cross-ecosystem feature comparison and a reproducible benchmark suite comparing **`prism` (Crystal)** against shader compilers, headless engine bakers, and procedural texture/LUT tools (`Godot 4.8`, `glslangValidator`, `Python + NumPy`, `Google Filament cmgen`, and `Substance 3D Designer`).

---

## 1. Cross-Ecosystem Feature Comparison

| Feature | `prism` (Crystal 0.5.0) | `Godot 4.8` (`FastNoiseLite` / headless) | `glslangValidator` / `spirv-opt` (C++) | `Filament cmgen` (C++) | `Substance 3D Designer` | `Python` + `NumPy` scripts |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **Offline 2D/3D procedural noise baking** | Yes (NEON/AVX2 + `-Dexecution_context`) | Runtime / GDScript headless | No | No | Yes (node graphs) | Custom NumPy |
| **Physical Bruneton/Hillaire atmosphere LUTs** | Yes (`prism atmo` + `.gdshaderinc`) | Shader runtime | No | No | No | Custom NumPy |
| **3D directional shadow/AO volume baking** | Yes (`prism vol`) | No | No | No | No | Custom NumPy |
| **Sky IBL (L2 SH + GGX + split-sum BRDF LUT)** | Yes (`prism ibl`) | Runtime cubemap | No | Yes (`cmgen`) | No | Custom NumPy |
| **`.cube` / parametric 3D LUT strips** | Yes (`prism lut`) | Manual import | No | No | LUT node | Custom NumPy |
| **`.gdshader` `#include` + `use_baked_*` branch folding + dead-helper strip** | Yes (`prism shader cook`) | No (runtime uniform branch) | Standard `#include` / SPIR-V opt | No | No | Regex preprocessors |
| **Godot 4 static GPU budget & mobile TBDR lint** | Yes (`prism check`) | Runtime errors only | GLSL/Vulkan syntax only | No | No | Custom scripts |
| **Godot 4 `.import` sidecar emission (`texture_3d` / HDR)** | Yes (`--emit-import`) | Editor import only | No | No | No | Manual `.import` |

---

## 2. Benchmark Environment & Methodology

* **Host:** `Darwin 25.6.0 arm64` — **Apple M5** (10 CPU cores)
* **Tools Benchmarked:**
  * **`prism` (`0.5.0`)** — compiled with `shards build --release -Dexecution_context`
  * **`Godot` (`4.8.stable`)** — headless `godot --headless --script benchmarks/adapters/godot_bake_bench.gd`
  * **`glslangValidator` (`11:16.7.0`)** — Khronos GLSL-to-SPIR-V reference validator (`brew install glslang`)
  * **`Python` (`3.13`) + `NumPy` (`2.5.5`)** — vectorized procedural bakers (`benchmarks/adapters/numpy_bakers.py`) and shader preprocessor (`benchmarks/adapters/shader_prep.py`)
* **Protocol:** 1 warmup run + 5 measured runs per workload; median wall-clock time via `Time.instant`, peak resident set size (**Peak RSS**) via `/usr/bin/time -l`. All fixtures and outputs live in `/tmp/prism-bench` (override via `PRISM_BENCH_DIR`).
* **Shader Corpus (P6):** `40` `.gdshader` files (`2,110` lines across 4 archetypes: volumetric nebula raymarch, planet atmosphere scattering, hull fracture PBR, optical post-process) + `3` shared `.gdshaderinc` files (`103` lines), plus `40` matching standalone `.frag` GLSL 450 shaders (`5,240` lines).
* **Fairness disclosures:**
  * **P1 & P2 (`Godot 4.8`):** Includes headless Godot engine initialization (~300 ms / ~363 MB RSS) per CLI invocation; additionally, Godot `3D` noise sampling runs inside a GDScript voxel loop (`get_noise_3d`) because `FastNoiseLite.get_image_3d` returns an array of `Image` slices that must be packed into a 2D slice-sheet.
  * **P3 & P4 (`Python + NumPy`):** Runs equivalent Bruneton/Hillaire 32-direction spherical raymarch integration (`atmo`) and `128×64` HDR sky + L2 SH projection + 64-sample GGX prefilter + split-sum BRDF LUT (`ibl`).
  * **P6a (`shader cook`):** `prism shader cook` resolves `#include`, folds `use_baked_*` uniform branches, and tree-shakes unreachable helper functions (shrinking the 40 cooked shaders from `142.7 KB` down to `71.8 KB`), whereas `shader_prep.py` only inlines `#include` and substitutes uniform constants without dead-code stripping.
  * **P6b (`check` vs `glslangValidator`):** `prism check` statically audits `.gdshader` files against Godot 4 and mobile GPU budgets (`instance uniform` caps, loop nesting, `discard`/screen/depth TBDR hazards, duplicate helpers), whereas `glslangValidator` runs full GLSL 450 front-end parsing on the `40` standalone `.frag` shaders (`5,240` lines).

---

## 3. Measured Results

### P1: 2D Procedural Seamless Noise Baking (`512×512` RGBA8 PNG)

| Tool | Mode | Median Time | Min – Max | Peak RSS | Output Size |
| :--- | :--- | ---: | ---: | ---: | ---: |
| **`prism`** | `bake --preset vfx_noise -j 10` | **50.5 ms** | 48.9 – 52.3 ms | **10.0 MB** | 441.5 KB |
| `Python + NumPy` | vectorized periodic FBM | 144.1 ms | 143.4 – 153.5 ms | 75.8 MB | 844.7 KB |
| **`prism`** | `bake --preset vfx_noise -j 1` | 154.5 ms | 154.1 – 154.7 ms | **9.4 MB** | 441.5 KB |
| `Godot 4.8` | headless `FastNoiseLite` | 334.1 ms | 330.9 – 337.8 ms | 362.7 MB | 134.5 KB |

### P2: 3D Volumetric Noise Baking (`64³` → `512×512` Slice-Sheet PNG)

| Tool | Mode | Median Time | Min – Max | Peak RSS | Output Size |
| :--- | :--- | ---: | ---: | ---: | ---: |
| **`prism`** | `bake --preset nebula_volume -j 10` | **41.2 ms** | 40.0 – 44.0 ms | **9.9 MB** | 806.0 KB |
| **`prism`** | `bake --preset nebula_volume -j 1` | 89.4 ms | 89.0 – 89.8 ms | **9.3 MB** | 806.0 KB |
| `Python + NumPy` | vectorized 3D FBM slice-sheet | 105.6 ms | 105.1 – 107.5 ms | 79.8 MB | 269.6 KB |
| `Godot 4.8` | headless `FastNoiseLite` 3D GDScript | 330.3 ms | 324.7 – 333.3 ms | 362.9 MB | 192.5 KB |

### P3: Physical Atmosphere LUTs (`earthlike`: `256×64` Transmittance + `32×32` 32-dir Raymarched Multi-Scattering `.hdr`)

| Tool | Mode | Median Time | Min – Max | Peak RSS | Output Size |
| :--- | :--- | ---: | ---: | ---: | ---: |
| **`prism`** | `atmo --preset earthlike -j 10` | **17.1 ms** | 16.6 – 20.6 ms | **6.0 MB** | 38.8 KB |
| `Python + NumPy` | raymarched LUT + `.hdr` writer | 70.0 ms | 69.0 – 73.7 ms | 33.2 MB | 68.1 KB |

### P4: Sky IBL Prefiltering + Split-Sum BRDF LUT (`deep_space`: L2 SH + GGX + BRDF)

| Tool | Mode | Median Time | Min – Max | Peak RSS | Output Size |
| :--- | :--- | ---: | ---: | ---: | ---: |
| **`prism`** | `ibl --preset deep_space --emit-brdf-lut -j 10` | **24.6 ms** | 24.4 – 26.0 ms | **7.1 MB** | 76.1 KB |
| `Python + NumPy` | L2 SH + GGX + BRDF LUT `.hdr` | 55.4 ms | 54.8 – 56.2 ms | 33.7 MB | 74.1 KB |

### P5: 3D Color-Grading LUT (`32³` Strip PNG)

| Tool | Mode | Median Time | Min – Max | Peak RSS | Output Size |
| :--- | :--- | ---: | ---: | ---: | ---: |
| **`prism`** | `lut --preset deep_space_cinema --size 32` | **7.2 ms** | 6.9 – 7.4 ms | **6.5 MB** | 11.7 KB |
| `Python + NumPy` | `32³` ACES strip PNG | 43.0 ms | 42.0 – 44.2 ms | 33.2 MB | 51.8 KB |

### P6: Shader Cooking & Static GPU Budget Auditing (`40` Shaders: `2,110` `.gdshader` + `103` `.gdshaderinc` lines / `5,240` `.frag` lines)

| Stage | Tool | Mode | Median Time | Min – Max | Peak RSS | Cooked Output |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: |
| **P6a Cook** | `Python regex prep` | `#include` + replace *(no dead-strip)* | **21.3 ms** | 20.5 – 22.8 ms | 17.7 MB | 142.7 KB |
| **P6a Cook** | **`prism`** | `shader cook` (`#include` + fold + dead-strip) | **25.3 ms** | 24.4 – 26.0 ms | **8.5 MB** | **71.8 KB** |
| **P6b Audit** | **`prism`** | `check --target godot4 --profile mobile` | **16.5 ms** | 13.4 – 19.2 ms | **9.1 MB** | — |
| **P6b Compile** | `glslangValidator` | single batch invocation (`40` `.frag`) | 99.0 ms | 82.0 – 100.0 ms | 49.3 MB | — |
| **P6b Compile** | `glslangValidator` | `xargs -P 10` (`40` `.frag`) | 393.1 ms | 353.2 – 452.8 ms | 49.0 MB | — |

---

## 4. Reproducing the Benchmarks

```sh
# 1. Build prism release binary with multi-core ExecutionContext support
shards build --release -Dexecution_context

# 2. Ensure optional competitors are installed (Godot 4, glslangValidator, Python + NumPy)
brew install glslang

# 3. Compile and run the benchmark harness (writes results to /tmp/prism-bench/results.json)
crystal build --release benchmarks/run.cr -o /tmp/prism-bench/bench_runner
/tmp/prism-bench/bench_runner --runs 5
```
