require "luster"
require "./prism/errors"
require "./prism/parallel"
require "./prism/simd"
require "./prism/math/noise"
require "./prism/math/stbn"
require "./prism/bake/recipe"
require "./prism/bake/presets"
require "./prism/bake/godot_import"
require "./prism/bake/baker"
require "./prism/atmo/recipe"
require "./prism/atmo/integrator"
require "./prism/volume/mesh_loader"
require "./prism/volume/voxelizer"
require "./prism/volume/recipe"
require "./prism/volume/baker"
require "./prism/lut/cube_parser"
require "./prism/lut/recipe"
require "./prism/lut/baker"
require "./prism/ibl/recipe"
require "./prism/ibl/baker"
require "./prism/shader/metrics"
require "./prism/shader/parser"
require "./prism/shader/analyzer"
require "./prism/shader/checker"
require "./prism/shader/godot_validator"
require "./prism/shader/cooker"

# Pure-Crystal shader optimizer, static GPU budget auditor, offline procedural
# 2D/3D texture baker, and physical atmosphere LUT precomputer targeting Godot 4.
module Prism
  VERSION = "0.5.1"

  alias Severity = Luster::Severity
  alias AuditIssue = Luster::AuditIssue
  alias Target = Luster::Target

  def self.bake(
    recipe : Bake::Recipe,
    output_dir : String,
    jobs : Int32 = Parallel.default_jobs,
    res_root : String? = nil,
  ) : Bake::BakeResult
    Bake::Baker.bake(recipe, output_dir: output_dir, jobs: jobs, res_root: res_root)
  end

  def self.bake_preset(
    preset : String,
    output_dir : String,
    dimensions : Array(Int32)? = nil,
    format : Luster::Format = Luster::Format::PNG,
    bit_depth : Int32 = 8,
    emit_godot_import : Bool = false,
    jobs : Int32 = Parallel.default_jobs,
    res_root : String? = nil,
  ) : Bake::BakeResult
    recipe = Bake::Presets.recipe_for(
      preset,
      dimensions: dimensions,
      format: format,
      bit_depth: bit_depth,
      emit_godot_import: emit_godot_import
    )
    Bake::Baker.bake(recipe, output_dir: output_dir, jobs: jobs, res_root: res_root)
  end

  def self.atmo(
    recipe : Atmo::Recipe,
    output_dir : String,
    include_dir : String? = nil,
    jobs : Int32 = Parallel.default_jobs,
    res_root : String? = nil,
  ) : Atmo::AtmoResult
    Atmo::Integrator.bake(
      recipe,
      output_dir: output_dir,
      include_dir: include_dir,
      jobs: jobs,
      res_root: res_root
    )
  end

  def self.bake_volume(
    recipe : Volume::Recipe,
    output_dir : String,
    include_dir : String? = nil,
    jobs : Int32 = Parallel.default_jobs,
    res_root : String? = nil,
    source_root : String? = nil,
  ) : Volume::VolumeResult
    Volume::Baker.bake(
      recipe,
      output_dir: output_dir,
      include_dir: include_dir,
      jobs: jobs,
      res_root: res_root,
      source_root: source_root
    )
  end

  def self.bake_lut(
    recipe : Lut::Recipe,
    output_dir : String,
    jobs : Int32 = Parallel.default_jobs,
    res_root : String? = nil,
  ) : Lut::LutResult
    Lut::Baker.bake(recipe, output_dir: output_dir, jobs: jobs, res_root: res_root)
  end

  def self.bake_ibl(
    recipe : IBL::Recipe,
    output_dir : String,
    include_dir : String? = nil,
    jobs : Int32 = Parallel.default_jobs,
    res_root : String? = nil,
    source_root : String? = nil,
  ) : IBL::IblResult
    IBL::Baker.bake(
      recipe,
      output_dir: output_dir,
      include_dir: include_dir,
      jobs: jobs,
      res_root: res_root,
      source_root: source_root
    )
  end

  def self.validate_shaders_godot(
    paths : Array(String),
    project_root : String,
    godot_bin : String? = nil,
  ) : Array(Luster::AuditIssue)
    Shader::GodotValidator.validate(paths, project_root: project_root, godot_bin: godot_bin)
  end

  def self.inspect_shader(path : String) : Shader::ShaderMetrics
    Shader::Analyzer.analyze_file(path)
  end

  def self.inspect_shaders(
    paths : Array(String),
    jobs : Int32 = Parallel.default_jobs,
  ) : Array(Shader::ShaderMetrics)
    Shader::Analyzer.analyze_many(paths, jobs: jobs)
  end

  def self.check_shaders(
    paths : Array(String),
    options : Shader::CheckOptions = Shader::CheckOptions.new,
    jobs : Int32 = Parallel.default_jobs,
  ) : Shader::CheckReport
    Shader::Checker.check_paths(paths, options: options, jobs: jobs)
  end

  def self.cook_shader(
    source_path : String,
    output_path : String,
    options : Shader::CookOptions = Shader::CookOptions.new,
  ) : Shader::CookResult
    Shader::Cooker.cook_file(source_path, output_path, options: options)
  end
end
