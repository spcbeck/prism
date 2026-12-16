require "file_utils"
require "json"
require "option_parser"
require "process"

struct PrismBenchResult
  include JSON::Serializable

  property workload : String
  property tool : String
  property mode : String
  property runs : Int32
  property median_ms : Float64
  property min_ms : Float64
  property max_ms : Float64
  property peak_rss_mb : Float64
  property output_bytes : Int64
  property notes : String

  def initialize(
    @workload : String,
    @tool : String,
    @mode : String,
    @runs : Int32,
    @median_ms : Float64,
    @min_ms : Float64,
    @max_ms : Float64,
    @peak_rss_mb : Float64,
    @output_bytes : Int64,
    @notes : String,
  )
  end
end

struct PrismBenchReport
  include JSON::Serializable

  property generated_at : String
  property host_os : String
  property cpu : String
  property cpu_cores : Int32
  property prism_version : String
  property runs_per_case : Int32
  property results : Array(PrismBenchResult)

  def initialize(
    @generated_at : String,
    @host_os : String,
    @cpu : String,
    @cpu_cores : Int32,
    @prism_version : String,
    @runs_per_case : Int32,
    @results : Array(PrismBenchResult),
  )
  end
end

module PrismBench
  def self.detect_cpu : String
    {% if flag?(:darwin) %}
      out = `sysctl -n machdep.cpu.brand_string 2>/dev/null`.strip
      out.empty? ? "Apple Silicon" : out
    {% else %}
      "Unknown CPU"
    {% end %}
  end

  def self.find_python_with_numpy : String?
    candidates = [
      ENV["PRISM_PYTHON"]?,
      File.expand_path("../../facet/bench/.tools/venv/bin/python", __DIR__),
      Process.find_executable("python3"),
    ].compact

    candidates.each do |py|
      next unless File::Info.executable?(py)
      status = Process.run(py, ["-c", "import numpy, zlib"], output: Process::Redirect::Close, error: Process::Redirect::Close)
      return py if status.success?
    end
    nil
  end

  def self.dir_bytes(path : String) : Int64
    return File.size(path).to_i64 if File.file?(path)
    return 0_i64 unless Dir.exists?(path)
    total = 0_i64
    Dir.glob(File.join(path, "**", "*")).each do |entry|
      total += File.size(entry).to_i64 if File.file?(entry)
    end
    total
  end

  def self.run_timed(cmd : String, args : Array(String), allowed_exit_codes : Array(Int32) = [0]) : {Float64, Float64}
    t0 = Time.instant
    stderr = IO::Memory.new
    stdout = IO::Memory.new
    status = Process.run("/usr/bin/time", ["-l", cmd] + args, output: stdout, error: stderr)
    elapsed_ms = (Time.instant - t0).total_milliseconds
    unless allowed_exit_codes.includes?(status.exit_code)
      raise "Command failed (#{status.exit_code}): #{cmd} #{args.join(" ")}\n#{stdout}\n#{stderr}"
    end
    rss_bytes = 0_i64
    stderr.to_s.each_line do |line|
      if line =~ /^\s*(\d+)\s+maximum resident set size/
        rss_bytes = $1.to_i64
        break
      end
    end
    {elapsed_ms, rss_bytes.to_f64 / (1024.0 * 1024.0)}
  end

  def self.measure(
    workload : String,
    tool : String,
    mode : String,
    warmup : Int32,
    runs : Int32,
    output_path : String,
    allowed_exit_codes : Array(Int32) = [0],
    notes : String = "",
    &block : -> {String, Array(String)}
  ) : PrismBenchResult
    times = [] of Float64
    rss_vals = [] of Float64
    (warmup + runs).times do |i|
      is_warmup = i < warmup
      cmd, args = block.call
      elapsed_ms, rss_mb = run_timed(cmd, args, allowed_exit_codes)
      unless is_warmup
        times << elapsed_ms
        rss_vals << rss_mb
      end
    end
    sorted = times.sort
    median_ms = sorted[sorted.size // 2]
    peak_rss = rss_vals.max
    out_bytes = output_path.empty? ? 0_i64 : dir_bytes(output_path)
    puts "  [#{workload}] #{tool} (#{mode}): #{median_ms.round(1)} ms (min #{sorted.first.round(1)}, max #{sorted.last.round(1)}), #{peak_rss.round(1)} MB RSS, #{(out_bytes / 1024.0).round(1)} KB"
    PrismBenchResult.new(
      workload: workload,
      tool: tool,
      mode: mode,
      runs: runs,
      median_ms: median_ms.round(2),
      min_ms: sorted.first.round(2),
      max_ms: sorted.last.round(2),
      peak_rss_mb: peak_rss.round(2),
      output_bytes: out_bytes,
      notes: notes
    )
  end

  def self.generate_shader_corpus(fixtures_dir : String) : {String, String, String}
    gd_dir = File.join(fixtures_dir, "shaders_gd")
    inc_dir = File.join(fixtures_dir, "shaders_inc")
    frag_dir = File.join(fixtures_dir, "shaders_frag")
    FileUtils.mkdir_p(gd_dir)
    FileUtils.mkdir_p(inc_dir)
    FileUtils.mkdir_p(frag_dir)

    noise_inc = <<-GLSL
      float hash21(vec2 p) {
        p = fract(p * vec2(123.34, 456.21));
        p += dot(p, p + 45.32);
        return fract(p.x * p.y);
      }

      float hash31(vec3 p) {
        p = fract(p * vec3(443.897, 441.423, 437.195));
        p += dot(p, p.yzx + 19.19);
        return fract((p.x + p.y) * p.z);
      }

      float value_noise2(vec2 p) {
        vec2 i = floor(p);
        vec2 f = fract(p);
        vec2 u = f * f * (3.0 - 2.0 * f);
        float a = hash21(i);
        float b = hash21(i + vec2(1.0, 0.0));
        float c = hash21(i + vec2(0.0, 1.0));
        float d = hash21(i + vec2(1.0, 1.0));
        return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
      }

      float value_noise3(vec3 p) {
        vec3 i = floor(p);
        vec3 f = fract(p);
        vec3 u = f * f * (3.0 - 2.0 * f);
        float n000 = hash31(i + vec3(0.0, 0.0, 0.0));
        float n100 = hash31(i + vec3(1.0, 0.0, 0.0));
        float n010 = hash31(i + vec3(0.0, 1.0, 0.0));
        float n110 = hash31(i + vec3(1.0, 1.0, 0.0));
        float n001 = hash31(i + vec3(0.0, 0.0, 1.0));
        float n101 = hash31(i + vec3(1.0, 0.0, 1.0));
        float n011 = hash31(i + vec3(0.0, 1.0, 1.0));
        float n111 = hash31(i + vec3(1.0, 1.0, 1.0));
        float nx00 = mix(n000, n100, u.x);
        float nx10 = mix(n010, n110, u.x);
        float nx01 = mix(n001, n101, u.x);
        float nx11 = mix(n011, n111, u.x);
        return mix(mix(nx00, nx10, u.y), mix(nx01, nx11, u.y), u.z);
      }

      float fbm_2d(vec2 p) {
        float acc = 0.0;
        float amp = 0.5;
        for (int i = 0; i < 5; i++) {
          acc += amp * value_noise2(p);
          p = p * 2.03 + vec2(17.1, 31.7);
          amp *= 0.5;
        }
        return acc;
      }

      float fbm_3d(vec3 p) {
        float acc = 0.0;
        float amp = 0.5;
        for (int i = 0; i < 4; i++) {
          acc += amp * value_noise3(p);
          p = p * 2.07 + vec3(11.3, 23.7, 7.9);
          amp *= 0.5;
        }
        return acc;
      }

      float unused_curl_helper(vec3 p) {
        return sin(p.x * 4.0) * cos(p.y * 4.0) + sin(p.z * 3.0);
      }
      GLSL

    pbr_inc = <<-GLSL
      vec3 triplanar_weights(vec3 n, float sharpness) {
        vec3 w = pow(abs(n), vec3(sharpness));
        return w / max(w.x + w.y + w.z, 1e-4);
      }

      vec3 blend_rnm(vec3 n1, vec3 n2) {
        n1.z += 1.0;
        n2.xy = -n2.xy;
        return normalize(n1 * dot(n1, n2) - n2 * n1.z);
      }

      vec3 aces_tonemap(vec3 x) {
        return clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), vec3(0.0), vec3(1.0));
      }

      float fresnel_schlick(float cos_theta, float f0) {
        return f0 + (1.0 - f0) * pow(clamp(1.0 - cos_theta, 0.0, 1.0), 5.0);
      }
      GLSL

    atmo_inc = <<-GLSL
      float rayleigh_phase(float cos_theta) {
        return 0.0596831 * (1.0 + cos_theta * cos_theta);
      }

      float mie_phase(float cos_theta, float g) {
        float g2 = g * g;
        float denom = max(1.0 + g2 - 2.0 * g * cos_theta, 1e-3);
        return (1.0 - g2) / (12.56637 * pow(denom, 1.5));
      }

      vec2 ray_sphere_intersect(vec3 ro, vec3 rd, float rad) {
        float b = dot(ro, rd);
        float c = dot(ro, ro) - rad * rad;
        float h = b * b - c;
        if (h < 0.0) { return vec2(-1.0); }
        float s = sqrt(h);
        return vec2(-b - s, -b + s);
      }
      GLSL

    File.write(File.join(inc_dir, "noise_3d.gdshaderinc"), noise_inc)
    File.write(File.join(inc_dir, "pbr_helpers.gdshaderinc"), pbr_inc)
    File.write(File.join(inc_dir, "atmo_sampling.gdshaderinc"), atmo_inc)

    shared_frag_lib = noise_inc + "\n" + pbr_inc + "\n" + atmo_inc

    40.times do |i|
      idx = i.to_s.rjust(2, '0')
      archetype = i % 4
      scale = (3.0 + (i % 7)).round(1)

      gd_body = case archetype
                when 0
                  <<-GD
                  shader_type spatial;
                  render_mode unshaded, cull_front;
                  #include "noise_3d.gdshaderinc"
                  #include "pbr_helpers.gdshaderinc"

                  uniform bool use_baked_vol_tex = false;
                  uniform bool use_baked_vfx_tex = false;
                  uniform sampler3D baked_vol_tex;
                  uniform sampler2D baked_vfx_tex;
                  uniform vec4 nebula_core : source_color = vec4(0.85, 0.35, 0.95, 1.0);
                  uniform vec4 nebula_rim : source_color = vec4(0.15, 0.45, 0.95, 1.0);
                  uniform float density_scale = 1.4;
                  uniform float step_jitter = 0.25;
                  instance uniform float seed_offset = #{(i * 0.17).round(2)};
                  instance uniform float pulse_phase = 0.0;
                  instance uniform float glow_boost = 1.0;

                  varying vec3 v_local_pos;
                  varying vec3 v_world_pos;
                  varying vec3 v_view_dir;

                  float local_unused_vol_#{idx}(vec3 p) {
                    return dot(p, p) * 0.125;
                  }

                  float sample_nebula_density(vec3 p) {
                    if (use_baked_vol_tex) {
                      vec3 uvw = clamp(p * 0.5 + 0.5, vec3(0.0), vec3(1.0));
                      return texture(baked_vol_tex, uvw).r * density_scale;
                    } else {
                      return fbm_3d(p * #{scale} + vec3(seed_offset)) * density_scale;
                    }
                  }

                  void vertex() {
                    v_local_pos = VERTEX;
                    v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
                    v_view_dir = normalize(CAMERA_POSITION_WORLD - v_world_pos);
                  }

                  void fragment() {
                    vec3 ro = v_local_pos;
                    vec3 rd = normalize(v_view_dir);
                    float accum_d = 0.0;
                    vec3 accum_c = vec3(0.0);
                    float dt = 0.08;
                    for (int s = 0; s < 12; s++) {
                      float t = (float(s) + step_jitter) * dt;
                      vec3 pos = ro - rd * t;
                      float d = sample_nebula_density(pos);
                      float scatter = 0.0;
                      for (int l = 0; l < 2; l++) {
                        scatter += sample_nebula_density(pos + vec3(0.15 * float(l + 1), 0.1, 0.0));
                      }
                      vec3 col = mix(nebula_rim.rgb, nebula_core.rgb, clamp(d, 0.0, 1.0));
                      accum_c += (1.0 - accum_d) * col * d * (0.4 + 0.6 * exp(-scatter)) * dt * 3.0;
                      accum_d += (1.0 - accum_d) * d * dt * 2.5;
                    }
                    if (accum_d < 0.01) { discard; }
                    ALBEDO = aces_tonemap(accum_c * glow_boost + vec3(pulse_phase * 0.05));
                    ALPHA = clamp(accum_d, 0.0, 1.0);
                  }
                  GD
                when 1
                  <<-GD
                  shader_type spatial;
                  render_mode blend_add, depth_draw_never, cull_front, unshaded;
                  #include "atmo_sampling.gdshaderinc"
                  #include "pbr_helpers.gdshaderinc"

                  uniform sampler2D depth_tex : hint_depth_texture;
                  uniform bool use_baked_vfx_tex = false;
                  uniform sampler2D atmo_transmittance;
                  uniform vec3 sun_dir = vec3(0.577, 0.577, 0.577);
                  uniform vec3 rayleigh_coeff = vec3(0.0058, 0.0135, 0.0331);
                  uniform float planet_radius = 6360.0;
                  uniform float atmo_radius = 6460.0;
                  uniform float mie_g = 0.78;
                  instance uniform float atmo_intensity = 1.2;
                  instance uniform float dust_density = #{(0.2 + (i % 5) * 0.1).round(2)};
                  instance uniform float twilight_shift = 0.15;

                  varying vec3 v_world_pos;
                  varying vec3 v_world_normal;

                  float local_unused_atmo_#{idx}(float h) {
                    return exp(-h * 0.125);
                  }

                  void vertex() {
                    v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
                    v_world_normal = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
                  }

                  void fragment() {
                    vec3 rd = normalize(v_world_pos - CAMERA_POSITION_WORLD);
                    vec3 ro = vec3(0.0, planet_radius + 12.0, 0.0);
                    vec2 hit = ray_sphere_intersect(ro, rd, atmo_radius);
                    float ray_len = max(hit.y - max(hit.x, 0.0), 0.0);
                    float dt = ray_len / 8.0;
                    vec3 optical_depth = vec3(0.0);
                    vec3 scatter_sum = vec3(0.0);
                    float cos_theta = dot(rd, normalize(sun_dir));
                    float pr = rayleigh_phase(cos_theta);
                    float pm = mie_phase(cos_theta, mie_g);
                    for (int i_step = 0; i_step < 8; i_step++) {
                      vec3 p = ro + rd * ((float(i_step) + 0.5) * dt);
                      float alt = max(length(p) - planet_radius, 0.0);
                      float dr = exp(-alt / 8.0) * dt;
                      float dm = exp(-alt / 1.2) * dt * (1.0 + dust_density);
                      optical_depth += rayleigh_coeff * dr + vec3(0.0044) * dm;
                      vec3 tr = exp(-optical_depth);
                      if (use_baked_vfx_tex) {
                        tr *= texture(atmo_transmittance, vec2(clamp(cos_theta * 0.5 + 0.5, 0.0, 1.0), clamp(alt / 100.0, 0.0, 1.0))).rgb;
                      }
                      scatter_sum += tr * (rayleigh_coeff * pr * dr + vec3(0.004) * pm * dm);
                    }
                    float rim = fresnel_schlick(abs(dot(v_world_normal, -rd)), 0.04);
                    ALBEDO = aces_tonemap(scatter_sum * atmo_intensity * (1.0 + rim * twilight_shift));
                  }
                  GD
                when 2
                  <<-GD
                  shader_type spatial;
                  #include "noise_3d.gdshaderinc"
                  #include "pbr_helpers.gdshaderinc"

                  uniform bool use_baked_vfx_tex = false;
                  uniform bool use_baked_vol_tex = false;
                  uniform sampler2D baked_vfx_tex;
                  uniform sampler2D albedo_tex : source_color;
                  uniform sampler2D normal_tex : hint_normal;
                  uniform vec4 base_tint : source_color = vec4(0.55, 0.58, 0.62, 1.0);
                  uniform vec4 scorch_tint : source_color = vec4(0.12, 0.09, 0.08, 1.0);
                  uniform float roughness_base = 0.52;
                  uniform float metallic_base = 0.82;
                  instance uniform float damage_amount = 0.0;
                  instance uniform float heat_glow = 0.0;
                  instance uniform float panel_wear = 0.35;
                  instance uniform float fracture_scale = #{scale};

                  varying vec3 v_obj_pos;
                  varying vec3 v_obj_norm;

                  float local_unused_hull_#{idx}(float x) {
                    return x * x * 0.25 + 0.1;
                  }

                  void vertex() {
                    v_obj_pos = VERTEX;
                    v_obj_norm = NORMAL;
                  }

                  void fragment() {
                    vec3 tw = triplanar_weights(v_obj_norm, 4.0);
                    float noise_val = 0.0;
                    if (use_baked_vfx_tex) {
                      noise_val = texture(baked_vfx_tex, UV).r;
                    } else {
                      float nx = fbm_2d(v_obj_pos.yz * fracture_scale);
                      float ny = fbm_2d(v_obj_pos.xz * fracture_scale);
                      float nz = fbm_2d(v_obj_pos.xy * fracture_scale);
                      noise_val = nx * tw.x + ny * tw.y + nz * tw.z;
                    }
                    if (noise_val + (1.0 - damage_amount) < 0.25) { discard; }
                    vec3 alb = texture(albedo_tex, UV).rgb * base_tint.rgb;
                    vec3 n_map = texture(normal_tex, UV).xyz * 2.0 - 1.0;
                    vec3 blended_n = blend_rnm(NORMAL, n_map);
                    float scorch = smoothstep(0.35, 0.85, noise_val * panel_wear + damage_amount);
                    ALBEDO = mix(alb, scorch_tint.rgb, scorch);
                    NORMAL = blended_n;
                    ROUGHNESS = clamp(roughness_base + scorch * 0.35, 0.05, 1.0);
                    METALLIC = clamp(metallic_base * (1.0 - scorch * 0.6), 0.0, 1.0);
                    EMISSION = vec3(1.0, 0.35, 0.08) * heat_glow * scorch;
                  }
                  GD
                else
                  <<-GD
                  shader_type spatial;
                  render_mode unshaded, cull_disabled;
                  #include "noise_3d.gdshaderinc"
                  #include "pbr_helpers.gdshaderinc"

                  uniform sampler2D screen_tex : hint_screen_texture;
                  uniform bool use_baked_vfx_tex = false;
                  uniform sampler2D baked_vfx_tex;
                  uniform float aberration_strength = 0.012;
                  uniform float lens_radius = 0.45;
                  uniform float halation_strength = 0.35;
                  instance uniform float distortion_gain = #{(0.5 + (i % 4) * 0.25).round(2)};
                  instance uniform float vignette_power = 1.4;

                  varying vec2 v_screen_pos;

                  float local_unused_post_#{idx}(vec2 uv) {
                    return length(uv - vec2(0.5));
                  }

                  void vertex() {
                    v_screen_pos = UV;
                  }

                  void fragment() {
                    vec2 centered = SCREEN_UV - vec2(0.5);
                    float r = length(centered);
                    vec2 dir = r > 1e-4 ? centered / r : vec2(0.0);
                    float warp = smoothstep(0.0, lens_radius, r) * distortion_gain;
                    vec3 sum_col = vec3(0.0);
                    for (int tap = 0; tap < 6; tap++) {
                      float fi = float(tap) / 5.0;
                      vec2 offset = dir * aberration_strength * warp * (fi - 0.5);
                      sum_col.r += texture(screen_tex, SCREEN_UV + offset * 1.15).r;
                      sum_col.g += texture(screen_tex, SCREEN_UV + offset).g;
                      sum_col.b += texture(screen_tex, SCREEN_UV - offset * 1.15).b;
                    }
                    sum_col /= 6.0;
                    float grain = use_baked_vfx_tex ? texture(baked_vfx_tex, UV * 4.0).r : fbm_2d(v_screen_pos * #{scale});
                    float vig = clamp(1.0 - pow(r * 1.35, vignette_power), 0.15, 1.0);
                    ALBEDO = aces_tonemap(sum_col * vig + vec3(grain * 0.04 * halation_strength));
                  }
                  GD
                end

      File.write(File.join(gd_dir, "shader_#{idx}.gdshader"), gd_body)

      frag_body = <<-FRAG
        #version 450
        layout(location = 0) in vec2 v_uv;
        layout(location = 1) in vec3 v_pos;
        layout(location = 2) in vec3 v_norm;
        layout(location = 0) out vec4 frag_color;
        layout(binding = 0) uniform sampler2D u_tex0;
        layout(binding = 1) uniform sampler3D u_vol0;

        #{shared_frag_lib}

        void main() {
          vec3 rd = normalize(v_pos + vec3(0.001, 0.002, 1.0));
          vec3 tw = triplanar_weights(normalize(v_norm + vec3(0.0, 1.0, 0.0)), 4.0);
          float acc = 0.0;
          vec3 col = vec3(0.0);
          for (int s = 0; s < 10; s++) {
            vec3 p = v_pos + rd * (float(s) * 0.1);
            float n = fbm_3d(p * #{scale});
            float r_p = rayleigh_phase(dot(rd, vec3(0.577, 0.577, 0.577)));
            float m_p = mie_phase(dot(rd, vec3(0.577, 0.577, 0.577)), 0.76);
            vec3 tr = exp(-vec3(0.0058, 0.0135, 0.0331) * (float(s) + 1.0));
            col += tr * (r_p + m_p) * n * 0.15;
            acc += n * 0.1;
          }
          float detail = fbm_2d(v_uv * #{scale}) * tw.x + texture(u_tex0, v_uv).r * tw.y + texture(u_vol0, clamp(v_pos * 0.5 + 0.5, 0.0, 1.0)).r * tw.z;
          float f = fresnel_schlick(abs(dot(normalize(v_norm + vec3(0.0, 0.0, 1.0)), -rd)), 0.04);
          vec3 mapped = aces_tonemap(col + vec3(detail * (0.4 + f)) * clamp(acc, 0.0, 1.0));
          frag_color = vec4(mapped, 1.0);
        }
        FRAG
      File.write(File.join(frag_dir, "shader_#{idx}.frag"), frag_body)
    end

    gd_lines = Dir.glob(File.join(gd_dir, "*.gdshader")).sum { |f| File.read(f).lines.size }
    inc_lines = Dir.glob(File.join(inc_dir, "*.gdshaderinc")).sum { |f| File.read(f).lines.size }
    frag_lines = Dir.glob(File.join(frag_dir, "*.frag")).sum { |f| File.read(f).lines.size }
    puts "Generated shader corpus: 40 .gdshader (#{gd_lines} lines) + 3 .gdshaderinc (#{inc_lines} lines), 40 .frag (#{frag_lines} lines)"

    {gd_dir, inc_dir, frag_dir}
  end
end

bench_dir = ENV["PRISM_BENCH_DIR"]? || "/tmp/prism-bench"
prism_bin = File.expand_path("../bin/prism", __DIR__)
adapters_dir = File.expand_path("adapters", __DIR__)
warmup = 1
runs = 5
jobs = System.cpu_count.to_i32

OptionParser.parse do |parser|
  parser.banner = "Usage: prism_bench [options]"
  parser.on("--bench-dir DIR", "Scratch/fixtures directory") { |v| bench_dir = v }
  parser.on("--prism PATH", "Path to prism binary") { |v| prism_bin = v }
  parser.on("--warmup N", "Warmup runs (default 1)") { |v| warmup = v.to_i }
  parser.on("--runs N", "Timed runs (default 5)") { |v| runs = v.to_i }
  parser.on("-j N", "--jobs N", "Parallel workers") { |v| jobs = v.to_i }
end

raise "prism binary not found at #{prism_bin}" unless File::Info.executable?(prism_bin)

fixtures_dir = File.join(bench_dir, "fixtures")
work_dir = File.join(bench_dir, "work")
FileUtils.rm_rf(fixtures_dir) if Dir.exists?(fixtures_dir)
FileUtils.rm_rf(work_dir) if Dir.exists?(work_dir)
FileUtils.mkdir_p(fixtures_dir)
FileUtils.mkdir_p(work_dir)

gd_dir, inc_dir, frag_dir = PrismBench.generate_shader_corpus(fixtures_dir)

py_numpy = PrismBench.find_python_with_numpy
godot_bin = Process.find_executable("godot")
glslang_bin = Process.find_executable("glslangValidator")

numpy_script = File.join(adapters_dir, "numpy_bakers.py")
godot_script = File.join(adapters_dir, "godot_bake_bench.gd")
shader_prep_script = File.join(adapters_dir, "shader_prep.py")

prism_ver = `#{prism_bin} --version`.strip
puts "Running prism benchmarks (#{prism_ver}, #{jobs} cores, warmup=#{warmup}, runs=#{runs})..."

results = [] of PrismBenchResult

# P1: 2D Procedural Seamless Noise Baking (512x512 RGBA8 PNG)
p1_prism_par = File.join(work_dir, "p1_prism_par")
results << PrismBench.measure("P1 2D Noise Bake (512x512)", "prism", "bake --preset vfx_noise -j #{jobs}", warmup, runs, p1_prism_par) do
  FileUtils.rm_rf(p1_prism_par)
  {prism_bin, ["bake", "--preset", "vfx_noise", "--size", "512x512", "-j", jobs.to_s, "-o", p1_prism_par]}
end

p1_prism_1t = File.join(work_dir, "p1_prism_1t")
results << PrismBench.measure("P1 2D Noise Bake (512x512)", "prism", "bake --preset vfx_noise -j 1", warmup, runs, p1_prism_1t) do
  FileUtils.rm_rf(p1_prism_1t)
  {prism_bin, ["bake", "--preset", "vfx_noise", "--size", "512x512", "-j", "1", "-o", p1_prism_1t]}
end

if py = py_numpy
  py_cmd = py
  p1_py = File.join(work_dir, "p1_numpy.png")
  results << PrismBench.measure("P1 2D Noise Bake (512x512)", "Python + NumPy", "vectorized periodic FBM", warmup, runs, p1_py) do
    File.delete?(p1_py)
    {py_cmd, [numpy_script, "bake2d", p1_py, "512"]}
  end
end

if gd = godot_bin
  gd_cmd = gd
  p1_gd = File.join(work_dir, "p1_godot.png")
  results << PrismBench.measure("P1 2D Noise Bake (512x512)", "Godot 4.8", "headless FastNoiseLite", warmup, runs, p1_gd, notes: "Includes headless Godot engine startup") do
    File.delete?(p1_gd)
    {gd_cmd, ["--headless", "--script", godot_script, "--", "2d", p1_gd, "512"]}
  end
end

# P2: 3D Volumetric Noise Baking (64^3 -> 512x512 slice sheet PNG)
p2_prism_par = File.join(work_dir, "p2_prism_par")
results << PrismBench.measure("P2 3D Volume Noise (64^3)", "prism", "bake --preset nebula_volume -j #{jobs}", warmup, runs, p2_prism_par) do
  FileUtils.rm_rf(p2_prism_par)
  {prism_bin, ["bake", "--preset", "nebula_volume", "--size", "64x64x64", "-j", jobs.to_s, "-o", p2_prism_par]}
end

p2_prism_1t = File.join(work_dir, "p2_prism_1t")
results << PrismBench.measure("P2 3D Volume Noise (64^3)", "prism", "bake --preset nebula_volume -j 1", warmup, runs, p2_prism_1t) do
  FileUtils.rm_rf(p2_prism_1t)
  {prism_bin, ["bake", "--preset", "nebula_volume", "--size", "64x64x64", "-j", "1", "-o", p2_prism_1t]}
end

if py = py_numpy
  py_cmd = py
  p2_py = File.join(work_dir, "p2_numpy.png")
  results << PrismBench.measure("P2 3D Volume Noise (64^3)", "Python + NumPy", "vectorized 3D FBM slice-sheet", warmup, runs, p2_py) do
    File.delete?(p2_py)
    {py_cmd, [numpy_script, "bake3d", p2_py, "64"]}
  end
end

if gd = godot_bin
  gd_cmd = gd
  p2_gd = File.join(work_dir, "p2_godot.png")
  results << PrismBench.measure("P2 3D Volume Noise (64^3)", "Godot 4.8", "headless FastNoiseLite 3D GDScript", warmup, runs, p2_gd, notes: "GDScript per-voxel loop + headless startup") do
    File.delete?(p2_gd)
    {gd_cmd, ["--headless", "--script", godot_script, "--", "3d", p2_gd, "64"]}
  end
end

# P3: Physical Atmosphere LUTs (earthlike: 256x64 transmittance + 32x32 multiscatter HDR)
p3_prism = File.join(work_dir, "p3_prism")
results << PrismBench.measure("P3 Atmosphere LUTs (earthlike)", "prism", "atmo --preset earthlike -j #{jobs}", warmup, runs, p3_prism) do
  FileUtils.rm_rf(p3_prism)
  {prism_bin, ["atmo", "--preset", "earthlike", "--no-include", "-j", jobs.to_s, "-o", p3_prism]}
end

if py = py_numpy
  py_cmd = py
  p3_py = File.join(work_dir, "p3_numpy")
  results << PrismBench.measure("P3 Atmosphere LUTs (earthlike)", "Python + NumPy", "raymarched LUT + .hdr writer", warmup, runs, p3_py) do
    FileUtils.rm_rf(p3_py)
    {py_cmd, [numpy_script, "atmo", p3_py]}
  end
end

# P4: Sky IBL Prefiltering + Split-Sum BRDF LUT
p4_prism = File.join(work_dir, "p4_prism")
results << PrismBench.measure("P4 Sky IBL + BRDF LUT", "prism", "ibl --preset deep_space --emit-brdf-lut -j #{jobs}", warmup, runs, p4_prism) do
  FileUtils.rm_rf(p4_prism)
  {prism_bin, ["ibl", "--preset", "deep_space", "--emit-brdf-lut", "--no-include", "-j", jobs.to_s, "-o", p4_prism]}
end

if py = py_numpy
  py_cmd = py
  p4_py = File.join(work_dir, "p4_numpy")
  results << PrismBench.measure("P4 Sky IBL + BRDF LUT", "Python + NumPy", "GGX + BRDF LUT .hdr writer", warmup, runs, p4_py) do
    FileUtils.rm_rf(p4_py)
    {py_cmd, [numpy_script, "ibl", p4_py]}
  end
end

# P5: 3D Color-Grading LUT (32^3)
p5_prism = File.join(work_dir, "p5_prism")
results << PrismBench.measure("P5 Color LUT (32^3 strip)", "prism", "lut --preset deep_space_cinema --size 32", warmup, runs, p5_prism) do
  FileUtils.rm_rf(p5_prism)
  {prism_bin, ["lut", "--preset", "deep_space_cinema", "--size", "32", "-j", jobs.to_s, "-o", p5_prism]}
end

if py = py_numpy
  py_cmd = py
  p5_py = File.join(work_dir, "p5_numpy.png")
  results << PrismBench.measure("P5 Color LUT (32^3 strip)", "Python + NumPy", "32^3 ACES strip PNG", warmup, runs, p5_py) do
    File.delete?(p5_py)
    {py_cmd, [numpy_script, "lut", p5_py, "32"]}
  end
end

# P6: Shader Cooking & Static GPU Budget Auditing (40 shaders)
p6_prism_cook = File.join(work_dir, "p6_prism_cook")
results << PrismBench.measure("P6a Shader Cook (40 shaders)", "prism", "shader cook (include + fold + strip)", warmup, runs, p6_prism_cook) do
  FileUtils.rm_rf(p6_prism_cook)
  {prism_bin, ["shader", "cook", gd_dir, "-o", p6_prism_cook, "-I", inc_dir, "-S", "use_baked_vfx_tex=true,use_baked_vol_tex=true", "-j", jobs.to_s]}
end

if py = py_numpy
  py_cmd = py
  p6_py_cook = File.join(work_dir, "p6_py_cook")
  results << PrismBench.measure("P6a Shader Cook (40 shaders)", "Python regex prep", "include + branch replace (no dead-strip)", warmup, runs, p6_py_cook) do
    FileUtils.rm_rf(p6_py_cook)
    {py_cmd, [shader_prep_script, gd_dir, p6_py_cook, inc_dir]}
  end
end

results << PrismBench.measure("P6b Shader Audit / Compile (40 shaders)", "prism", "check --target godot4 --profile mobile", warmup, runs, "", allowed_exit_codes: [0, 2], notes: "Static GPU budget, uniform caps, duplicate helper & TBDR checks") do
  {prism_bin, ["check", gd_dir, "--target", "godot4", "--profile", "mobile", "-j", jobs.to_s]}
end

if glslang = glslang_bin
  glsl_cmd = glslang
  results << PrismBench.measure("P6b Shader Audit / Compile (40 shaders)", "glslangValidator", "xargs -P #{jobs} (.frag GLSL check)", warmup, runs, "", notes: "Full GLSL 450 front-end parse on equivalent .frag files") do
    {"sh", ["-c", "ls #{frag_dir}/*.frag | xargs -n 1 -P #{jobs} #{glsl_cmd} -S frag >/dev/null"]}
  end
  results << PrismBench.measure("P6b Shader Audit / Compile (40 shaders)", "glslangValidator", "single batch invocation (40 .frag)", warmup, runs, "", notes: "Single-process GLSL 450 check across 40 files") do
    {"sh", ["-c", "#{glsl_cmd} -S frag #{frag_dir}/*.frag >/dev/null"]}
  end
end

report = PrismBenchReport.new(
  generated_at: Time.utc.to_s("%Y-%m-%dT%H:%M:%SZ"),
  host_os: `uname -srm`.strip,
  cpu: PrismBench.detect_cpu,
  cpu_cores: jobs,
  prism_version: prism_ver,
  runs_per_case: runs,
  results: results
)

out_json = File.join(bench_dir, "results.json")
File.write(out_json, report.to_pretty_json)
puts "Saved results to #{out_json}"
