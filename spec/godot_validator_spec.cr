require "./spec_helper"

describe Prism::Shader::GodotValidator do
  it "validates valid shaders cleanly and reports Godot compile errors on invalid shaders" do
    bin = Prism::Shader::GodotValidator.resolve_godot_bin
    unless bin
      pending!("Godot 4 binary not found in environment")
      next
    end

    with_temp_dir do |dir|
      File.write(File.join(dir, "project.godot"), <<-PG)
        config_version=5

        [application]
        config/name="PrismValidatorTest"
        PG

      ok_shader = File.join(dir, "valid.gdshader")
      bad_shader = File.join(dir, "broken.gdshader")

      File.write(ok_shader, <<-GD)
        shader_type spatial;
        uniform vec4 tint_col : source_color = vec4(1.0);
        void fragment() {
        \tALBEDO = tint_col.rgb;
        }
        GD

      File.write(bad_shader, <<-GD)
        shader_type spatial;
        void fragment() {
        \tALBEDO = unknown_symbol_for_test.rgb;
        }
        GD

      ok_issues = Prism.validate_shaders_godot([ok_shader], project_root: dir, godot_bin: bin)
      ok_issues.should be_empty

      bad_issues = Prism.validate_shaders_godot([ok_shader, bad_shader], project_root: dir, godot_bin: bin)
      bad_issues.size.should eq(1)
      bad_issues[0].path.should eq(File.expand_path(bad_shader))
      bad_issues[0].rule.should eq("shader.godot_compile_error")
      bad_issues[0].message.should contain(":3")

      # Compute .glsl shaders are skipped cleanly in headless mode instead of failing Shader ResourceLoader
      comp_shader = File.join(dir, "sim.glsl")
      File.write(comp_shader, "#[compute]\n#version 450\nlayout(local_size_x = 1) in;\nvoid main() {}\n")
      Prism.validate_shaders_godot([ok_shader, comp_shader], project_root: dir, godot_bin: bin).should be_empty
    end
  end
end
