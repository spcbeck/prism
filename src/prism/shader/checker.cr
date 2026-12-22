require "json"
require "luster"
require "./metrics"
require "./analyzer"

module Prism
  module Shader
    struct CheckOptions
      property target : Luster::Target?
      property profile : String?
      property max_instance_uniforms : Int32
      property warn_instance_uniforms : Int32
      property max_uniforms : Int32?
      property max_samplers : Int32?
      property max_sampler3d : Int32?
      property max_varyings : Int32?
      property max_loop_iterations : Int32?
      property max_nested_loop_product : Int32?
      property max_discards : Int32?
      property? warn_discard_on_mobile : Bool
      property? warn_screen_texture_on_mobile : Bool
      property? warn_depth_texture_on_mobile : Bool
      property? check_stencil : Bool
      property? check_hdr_output : Bool
      property? forbid_runtime_baked_branch : Bool
      property? forbid_duplicate_helpers : Bool
      property require_uniforms : Array(String)
      property require_global_uniforms : Array(String)
      property? strict : Bool

      def initialize(
        @target : Luster::Target? = Luster::Target::Godot4,
        @profile : String? = nil,
        @max_instance_uniforms : Int32 = 16,
        @warn_instance_uniforms : Int32 = 12,
        @max_uniforms : Int32? = nil,
        @max_samplers : Int32? = nil,
        @max_sampler3d : Int32? = nil,
        @max_varyings : Int32? = nil,
        @max_loop_iterations : Int32? = nil,
        @max_nested_loop_product : Int32? = nil,
        @max_discards : Int32? = nil,
        @warn_discard_on_mobile : Bool = false,
        @warn_screen_texture_on_mobile : Bool = false,
        @warn_depth_texture_on_mobile : Bool = false,
        @check_stencil : Bool = true,
        @check_hdr_output : Bool = false,
        @forbid_runtime_baked_branch : Bool = false,
        @forbid_duplicate_helpers : Bool = false,
        @require_uniforms : Array(String) = [] of String,
        @require_global_uniforms : Array(String) = [] of String,
        @strict : Bool = false,
      )
        prof = @profile.try(&.downcase)
        if prof == "mobile"
          @warn_discard_on_mobile = true
          @warn_screen_texture_on_mobile = true
          @warn_depth_texture_on_mobile = true
        elsif prof == "hdr"
          @check_hdr_output = true
        end
      end
    end

    struct CheckReport
      include JSON::Serializable

      getter files_checked : Int32
      getter? passed : Bool
      getter error_count : Int32
      getter warning_count : Int32
      getter metrics : Array(ShaderMetrics)
      getter issues : Array(Luster::AuditIssue)

      def initialize(
        @files_checked : Int32,
        @passed : Bool,
        @error_count : Int32,
        @warning_count : Int32,
        @metrics : Array(ShaderMetrics),
        @issues : Array(Luster::AuditIssue),
      )
      end
    end

    module Checker
      VALID_STENCIL_TOKENS = Set{
        "read",
        "write",
        "write_depth_fail",
        "compare_never",
        "compare_less",
        "compare_equal",
        "compare_less_or_equal",
        "compare_greater",
        "compare_not_equal",
        "compare_greater_or_equal",
        "compare_always",
      }

      def self.check_paths(
        paths : Array(String),
        options : CheckOptions = CheckOptions.new,
        jobs : Int32 = Parallel.default_jobs,
      ) : CheckReport
        metrics = Analyzer.analyze_many(paths, jobs: jobs)
        check_metrics(metrics, options)
      end

      def self.check_metrics(
        metrics : Array(ShaderMetrics),
        options : CheckOptions = CheckOptions.new,
      ) : CheckReport
        issues = [] of Luster::AuditIssue
        prof = options.profile.try(&.downcase)
        is_mobile = prof == "mobile"
        is_hdr = prof == "hdr"

        metrics.each do |m|
          if m.instance_uniforms > options.max_instance_uniforms
            issues << Luster::AuditIssue.new(
              path: m.path,
              rule: "shader.instance_uniform_limit",
              severity: Luster::Severity::Error,
              message: "Shader declares #{m.instance_uniforms} instance uniforms (limit #{options.max_instance_uniforms})"
            )
          elsif m.instance_uniforms > options.warn_instance_uniforms
            issues << Luster::AuditIssue.new(
              path: m.path,
              rule: "shader.instance_uniform_limit",
              severity: Luster::Severity::Warning,
              message: "Shader declares #{m.instance_uniforms} instance uniforms (approaching limit #{options.max_instance_uniforms})"
            )
          end

          if max_u = options.max_uniforms
            if m.uniforms > max_u
              issues << Luster::AuditIssue.new(
                path: m.path,
                rule: "shader.max_uniforms",
                severity: Luster::Severity::Error,
                message: "Shader declares #{m.uniforms} uniforms (max #{max_u})"
              )
            end
          end

          if max_s = options.max_samplers
            if m.samplers > max_s
              issues << Luster::AuditIssue.new(
                path: m.path,
                rule: "shader.max_samplers",
                severity: Luster::Severity::Error,
                message: "Shader declares #{m.samplers} samplers (max #{max_s})"
              )
            end
          end

          if max_s3 = options.max_sampler3d
            if m.sampler3d_count > max_s3
              issues << Luster::AuditIssue.new(
                path: m.path,
                rule: "shader.max_sampler3d",
                severity: Luster::Severity::Error,
                message: "Shader declares #{m.sampler3d_count} sampler3D textures (max #{max_s3})"
              )
            end
          end

          if max_v = options.max_varyings
            if m.varyings > max_v
              issues << Luster::AuditIssue.new(
                path: m.path,
                rule: "shader.max_varyings",
                severity: Luster::Severity::Error,
                message: "Shader declares #{m.varyings} varyings (max #{max_v})"
              )
            end
          end

          if max_l = options.max_loop_iterations
            if m.max_loop_iterations > max_l
              issues << Luster::AuditIssue.new(
                path: m.path,
                rule: "shader.max_loop_iterations",
                severity: Luster::Severity::Error,
                message: "Shader loop upper bound is #{m.max_loop_iterations} iterations (max #{max_l})"
              )
            end
          end

          if max_np = options.max_nested_loop_product
            if m.max_nested_loop_product > max_np
              issues << Luster::AuditIssue.new(
                path: m.path,
                rule: "shader.max_nested_loop_product",
                severity: Luster::Severity::Error,
                message: "Nested loop iteration product is #{m.max_nested_loop_product} (max #{max_np})"
              )
            end
          end

          if max_d = options.max_discards
            if m.discards > max_d
              issues << Luster::AuditIssue.new(
                path: m.path,
                rule: "shader.max_discards",
                severity: Luster::Severity::Error,
                message: "Shader contains #{m.discards} discard statements (max #{max_d})"
              )
            end
          end

          if (options.warn_discard_on_mobile? || is_mobile) && m.discards > 0
            issues << Luster::AuditIssue.new(
              path: m.path,
              rule: "shader.mobile_discard",
              severity: Luster::Severity::Warning,
              message: "Shader uses #{m.discards} fragment discard(s), disabling early-Z on mobile TBDR GPUs"
            )
          end

          if (options.warn_screen_texture_on_mobile? || is_mobile) && m.uses_screen_texture?
            issues << Luster::AuditIssue.new(
              path: m.path,
              rule: "shader.mobile_screen_texture",
              severity: Luster::Severity::Warning,
              message: "Shader samples hint_screen_texture, forcing a full-screen resolve copy on mobile GPUs"
            )
          end

          if (options.warn_depth_texture_on_mobile? || is_mobile) && m.uses_depth_texture?
            issues << Luster::AuditIssue.new(
              path: m.path,
              rule: "shader.mobile_depth_texture",
              severity: Luster::Severity::Warning,
              message: "Shader samples hint_depth_texture, forcing a tile depth buffer resolve on mobile TBDR GPUs"
            )
          end

          if options.check_stencil? && m.uses_stencil?
            check_stencil_rules(m, issues)
          end

          if is_mobile && m.uses_stencil? && m.stencil_modes.includes?("write_depth_fail") && (m.discards > 0 || m.uses_depth_test_inverted?)
            issues << Luster::AuditIssue.new(
              path: m.path,
              rule: "shader.mobile_stencil_tbdr",
              severity: Luster::Severity::Warning,
              message: "Shader combines stencil_mode write_depth_fail with discard or depth_test_inverted, defeating early-Z/Hi-Z on mobile TBDR GPUs"
            )
          end

          if (options.check_hdr_output? || is_hdr) && m.uses_hdr_output_clamp?
            issues << Luster::AuditIssue.new(
              path: m.path,
              rule: "shader.hdr_output_clamp",
              severity: Luster::Severity::Warning,
              message: "Shader hard-clamps EMISSION or COLOR to [0.0, 1.0], clipping highlights on Godot 4.7 HDR Output displays"
            )
          end

          if options.forbid_runtime_baked_branch? && !m.use_baked_flags.empty?
            issues << Luster::AuditIssue.new(
              path: m.path,
              rule: "shader.runtime_baked_branch",
              severity: Luster::Severity::Error,
              message: "Unspecialized runtime branch flag(s) present: #{m.use_baked_flags.join(", ")}"
            )
          end

          options.require_uniforms.each do |req|
            unless m.uniform_names.includes?(req)
              issues << Luster::AuditIssue.new(
                path: m.path,
                rule: "shader.missing_uniform",
                severity: Luster::Severity::Error,
                message: "Required uniform '#{req}' is not declared"
              )
            end
          end

          options.require_global_uniforms.each do |req|
            unless m.global_uniform_names.includes?(req)
              issues << Luster::AuditIssue.new(
                path: m.path,
                rule: "shader.missing_global_uniform",
                severity: Luster::Severity::Error,
                message: "Required global uniform '#{req}' is not declared"
              )
            end
          end
        end

        if options.forbid_duplicate_helpers?
          add_duplicate_helper_issues(metrics, issues)
        end

        error_count = issues.count(&.severity.error?)
        warning_count = issues.count(&.severity.warning?)
        passed = error_count == 0 && (!options.strict? || warning_count == 0)

        CheckReport.new(
          files_checked: metrics.size,
          passed: passed,
          error_count: error_count,
          warning_count: warning_count,
          metrics: metrics,
          issues: issues
        )
      end

      private def self.check_stencil_rules(m : ShaderMetrics, issues : Array(Luster::AuditIssue)) : Nil
        if m.shader_type != "spatial"
          issues << Luster::AuditIssue.new(
            path: m.path,
            rule: "shader.stencil_invalid_shader_type",
            severity: Luster::Severity::Error,
            message: "stencil_mode is only supported on spatial shaders in Godot 4.5+ (got shader_type #{m.shader_type})"
          )
        end

        m.stencil_modes.each do |token|
          if token.matches?(/\A-?\d+\z/)
            ref = token.to_i32?
            if ref.nil? || ref < 0 || ref > 255
              issues << Luster::AuditIssue.new(
                path: m.path,
                rule: "shader.stencil_reference_range",
                severity: Luster::Severity::Error,
                message: "stencil_mode reference value '#{token}' is outside valid range 0..255"
              )
            end
          elsif !VALID_STENCIL_TOKENS.includes?(token)
            issues << Luster::AuditIssue.new(
              path: m.path,
              rule: "shader.stencil_invalid_token",
              severity: Luster::Severity::Error,
              message: "Unknown stencil_mode token '#{token}'"
            )
          end
        end
      end

      private def self.add_duplicate_helper_issues(
        metrics : Array(ShaderMetrics),
        issues : Array(Luster::AuditIssue),
      ) : Nil
        by_hash = {} of String => Array({String, String})
        metrics.each do |m|
          m.helper_fingerprints.each do |fn_name, digest|
            list = by_hash[digest] ||= [] of {String, String}
            list << {m.path, fn_name}
          end
        end

        by_hash.each_value do |entries|
          unique_files = entries.map(&.[0]).uniq!
          next if unique_files.size < 2

          names = entries.map(&.[1]).uniq!.join("/")
          first_base = File.basename(entries.first[0])
          entries[1..].each do |path, fn_name|
            issues << Luster::AuditIssue.new(
              path: path,
              rule: "shader.duplicate_helper",
              severity: Luster::Severity::Warning,
              message: "Helper function '#{fn_name}' duplicates identical body (#{names}) also in #{first_base}; extract to .gdshaderinc"
            )
          end
        end
      end
    end
  end
end
