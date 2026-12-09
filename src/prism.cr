require "luster"
require "./prism/errors"
require "./prism/parallel"
require "./prism/math/noise"
require "./prism/bake/recipe"
require "./prism/bake/presets"
require "./prism/bake/godot_import"
require "./prism/bake/baker"
require "./prism/atmo/recipe"
require "./prism/atmo/integrator"
require "./prism/shader/metrics"
require "./prism/shader/parser"
require "./prism/shader/analyzer"
require "./prism/shader/checker"
require "./prism/shader/cooker"

# Pure-Crystal shader optimizer, static GPU budget auditor, offline procedural
# 2D/3D texture baker, and physical atmosphere LUT precomputer targeting Godot 4.
module Prism
  VERSION = "0.1.0"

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
