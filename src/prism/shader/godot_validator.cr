require "luster"
require "random/secure"
require "../errors"

module Prism
  module Shader
    # Runs headless Godot 4 to validate `.gdshader` files against Godot's real shader compiler.
    module GodotValidator
      DEFAULT_MACOS_GODOT = "/opt/homebrew/bin/godot"

      def self.resolve_godot_bin(explicit : String? = nil) : String?
        if exp = explicit
          stripped = exp.strip
          unless stripped.empty?
            return stripped if File::Info.executable?(stripped)
            found = Process.find_executable(stripped)
            return found if found
            raise ValidationError.new("Specified Godot executable not found: '#{exp}'")
          end
        end

        if env_bin = ENV["GODOT_BIN"]?
          unless env_bin.strip.empty?
            return env_bin if File::Info.executable?(env_bin)
            found = Process.find_executable(env_bin)
            return found if found
          end
        end

        if in_path = Process.find_executable("godot") || Process.find_executable("godot4")
          return in_path
        end

        File::Info.executable?(DEFAULT_MACOS_GODOT) ? DEFAULT_MACOS_GODOT : nil
      end

      def self.validate(
        paths : Array(String),
        project_root : String,
        godot_bin : String? = nil,
      ) : Array(Luster::AuditIssue)
        return [] of Luster::AuditIssue if paths.empty?
        gdshader_paths = paths.reject(&.downcase.ends_with?(".glsl"))
        return [] of Luster::AuditIssue if gdshader_paths.empty?

        bin = resolve_godot_bin(godot_bin)
        unless bin
          return [
            Luster::AuditIssue.new(
              path: File.expand_path(project_root),
              rule: "shader.godot_missing",
              severity: Luster::Severity::Error,
              message: "Godot executable not found for headless shader validation (set godot_bin or GODOT_BIN)"
            ),
          ]
        end

        abs_root = File.expand_path(project_root).rstrip('/')
        unless File.file?(File.join(abs_root, "project.godot"))
          return [
            Luster::AuditIssue.new(
              path: abs_root,
              rule: "shader.godot_missing_project",
              severity: Luster::Severity::Error,
              message: "Godot project.godot not found at '#{abs_root}'"
            ),
          ]
        end

        stamp = "#{Process.pid}_#{Time.utc.to_unix_ms}_#{Random::Secure.hex(6)}"
        manifest_path = File.join(Dir.tempdir, "prism_shader_manifest_#{stamp}.txt")
        script_path = File.join(Dir.tempdir, "prism_shader_validate_#{stamp}.gd")

        begin
          manifest_body = String.build do |io|
            gdshader_paths.each do |raw_path|
              abs_path = File.expand_path(raw_path)
              res_path = abs_path.starts_with?(abs_root + "/") ? "res://#{abs_path[(abs_root.size + 1)..]}" : ""
              io << abs_path << '\t' << res_path << '\n'
            end
          end
          File.write(manifest_path, manifest_body)
          File.write(script_path, build_validator_gdscript(manifest_path))

          out_io = IO::Memory.new
          err_io = IO::Memory.new
          status = Process.run(
            bin,
            ["--headless", "--path", abs_root, "-s", script_path],
            output: out_io,
            error: err_io
          )

          parse_output_issues(err_io.to_s + "\n" + out_io.to_s, status, gdshader_paths)
        ensure
          File.delete?(manifest_path)
          File.delete?(script_path)
        end
      end

      private def self.build_validator_gdscript(manifest_path : String) : String
        escaped = manifest_path.gsub("\\", "\\\\").gsub("\"", "\\\"")
        <<-GDSCRIPT
          extends SceneTree

          func _init() -> void:
          \tvar f := FileAccess.open("#{escaped}", FileAccess.READ)
          \tif f == null:
          \t\tprinterr("__PRISM_SH_MANIFEST_ERR__")
          \t\tquit(2)
          \t\treturn
          \twhile not f.eof_reached():
          \t\tvar line := f.get_line()
          \t\tif line.is_empty():
          \t\t\tcontinue
          \t\tvar cols := line.split("\\t")
          \t\tif cols.size() < 2:
          \t\t\tcontinue
          \t\tvar abs_path := cols[0]
          \t\tvar res_path := cols[1]
          \t\tprinterr("__PRISM_SH_BEGIN__:" + abs_path)
          \t\tvar sh: Shader = null
          \t\tif not res_path.is_empty():
          \t\t\tvar loaded := ResourceLoader.load(res_path, "Shader", ResourceLoader.CACHE_MODE_IGNORE)
          \t\t\tif loaded is Shader:
          \t\t\t\tsh = loaded as Shader
          \t\telse:
          \t\t\tsh = Shader.new()
          \t\t\tsh.code = FileAccess.get_file_as_string(abs_path)
          \t\tif sh == null:
          \t\t\tprinterr("__PRISM_SH_LOAD_FAIL__:" + abs_path)
          \t\telse:
          \t\t\tvar mat := ShaderMaterial.new()
          \t\t\tmat.shader = sh
          \t\t\tvar _u := sh.get_shader_uniform_list()
          \t\tprinterr("__PRISM_SH_END__:" + abs_path)
          \tquit(0)
          GDSCRIPT
      end

      private def self.parse_output_issues(
        output : String,
        status : Process::Status? = nil,
        validated_paths : Array(String) = [] of String,
      ) : Array(Luster::AuditIssue)
        issues = [] of Luster::AuditIssue
        current_path : String? = nil
        errors = [] of String
        manifest_err = false

        output.each_line do |line|
          stripped = line.strip
          if stripped == "__PRISM_SH_MANIFEST_ERR__"
            manifest_err = true
          elsif stripped.starts_with?("__PRISM_SH_BEGIN__:")
            current_path = stripped.lchop("__PRISM_SH_BEGIN__:")
            errors.clear
          elsif stripped.starts_with?("__PRISM_SH_END__:")
            if path = current_path
              unless errors.empty?
                issues << Luster::AuditIssue.new(
                  path: path,
                  rule: "shader.godot_compile_error",
                  severity: Luster::Severity::Error,
                  message: errors.uniq!.join(" | ")
                )
              end
            end
            current_path = nil
            errors.clear
          elsif current_path
            if stripped.starts_with?("__PRISM_SH_LOAD_FAIL__:")
              errors << "Godot failed to load shader resource"
            elsif stripped.starts_with?("SHADER ERROR:") ||
                  stripped.starts_with?("ERROR:") ||
                  stripped.includes?("Parse Error:") ||
                  stripped.includes?("Failed loading resource:")
              errors << stripped
            elsif stripped.starts_with?("at:") && !errors.empty?
              errors[-1] = "#{errors[-1]} (#{stripped})"
            end
          end
        end

        if manifest_err
          fallback_path = validated_paths.first?.try { |p| File.expand_path(p) } || "."
          issues << Luster::AuditIssue.new(
            path: fallback_path,
            rule: "shader.godot_validator_error",
            severity: Luster::Severity::Error,
            message: "Godot validator failed to open shader manifest"
          )
        elsif status && !status.success? && issues.empty?
          fallback_path = validated_paths.first?.try { |p| File.expand_path(p) } || "."
          issues << Luster::AuditIssue.new(
            path: fallback_path,
            rule: "shader.godot_validator_error",
            severity: Luster::Severity::Error,
            message: "Godot shader validator exited with status #{status.exit_code}"
          )
        end

        issues
      end
    end
  end
end
