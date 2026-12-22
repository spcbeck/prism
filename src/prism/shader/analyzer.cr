require "digest/sha256"
require "../parallel"
require "./metrics"
require "./parser"

module Prism
  module Shader
    module Analyzer
      SHADER_EXTENSIONS = Set{".gdshader", ".glsl"}

      def self.collect_files(paths : Array(String)) : Array(String)
        files = [] of String
        paths.each do |raw|
          p = File.expand_path(raw)
          if File.file?(p)
            files << p
          elsif Dir.exists?(p)
            Dir.glob(File.join(p, "**", "*")).each do |cand|
              next unless File.file?(cand)
              next if cand.includes?("/.git/") || cand.includes?("/.godot/") || cand.includes?("/.geode-cache/")
              files << File.expand_path(cand) if SHADER_EXTENSIONS.includes?(File.extname(cand).downcase)
            end
          else
            raise ShaderError.new("Shader path not found: '#{raw}'")
          end
        end
        files.uniq.sort!
      end

      def self.analyze_many(paths : Array(String), jobs : Int32 = Parallel.default_jobs) : Array(ShaderMetrics)
        files = collect_files(paths)
        Parallel.map(files, jobs: jobs) { |file| analyze_file(file) }
      end

      def self.analyze_file(path : String) : ShaderMetrics
        raise ShaderError.new("Shader file not found: '#{path}'") unless File.file?(path)
        src = File.read(path)
        analyze_source(src, File.expand_path(path))
      end

      def self.analyze_source(src : String, path : String = "<memory>") : ShaderMetrics
        clean = Parser.strip_comments(src)
        lines = src.lines.size
        bytes = src.bytesize.to_i64

        shader_type = clean[/^\s*shader_type\s+([A-Za-z_]\w*)\s*;/m, 1]? || "compute_or_glsl"
        render_modes = [] of String
        clean.scan(/^\s*render_mode\s+([^;]+);/m) do |match|
          match[1].split(',').each do |part|
            trimmed = part.strip
            render_modes << trimmed unless trimmed.empty?
          end
        end

        stencil_modes = [] of String
        clean.scan(/^\s*stencil_mode\s+([^;]+);/m) do |match|
          match[1].split(',').each do |part|
            trimmed = part.strip
            stencil_modes << trimmed unless trimmed.empty?
          end
        end

        uniform_names = [] of String
        global_uniform_names = [] of String
        instance_uniforms = 0
        total_uniforms = 0
        samplers = 0
        sampler3d_count = 0
        use_baked_flags = [] of String

        clean.scan(/^\s*(instance\s+|global\s+)?uniform\s+([A-Za-z_]\w*)\s+([A-Za-z_]\w*)(?:\s*\[\s*\d+\s*\])?/m) do |m|
          qualifier = m[1]?.try(&.strip) || ""
          utype = m[2]
          uname = m[3]
          total_uniforms += 1
          instance_uniforms += 1 if qualifier == "instance"
          if qualifier == "global"
            global_uniform_names << uname unless global_uniform_names.includes?(uname)
          end
          uniform_names << uname
          if utype.starts_with?("sampler")
            samplers += 1
            sampler3d_count += 1 if utype == "sampler3D"
          end
          if utype == "bool" && uname.starts_with?("use_baked")
            use_baked_flags << uname unless use_baked_flags.includes?(uname)
          end
        end

        varyings = clean.scan(/^\s*(?:flat\s+|smooth\s+)?varying\b/m).size
        discards = clean.scan(/\bdiscard\s*;/).size
        uses_depth_texture = clean.includes?("hint_depth_texture")
        uses_screen_texture = clean.includes?("hint_screen_texture")
        uses_stencil = !stencil_modes.empty?
        uses_depth_test_inverted = render_modes.includes?("depth_test_inverted")
        uses_hdr_output_clamp = detect_hdr_output_clamp?(clean)

        consts = extract_int_constants(clean)
        loops, max_loop_iter, max_nested_prod = analyze_loops(clean, consts)

        fns = Parser.extract_functions(clean)
        helper_names = [] of String
        fingerprints = {} of String => String
        fns.each do |func|
          next if Parser::ENTRYPOINTS.includes?(func.name)
          helper_names << func.name
          normalized_sig = "#{func.return_type}(#{func.params.gsub(/\s+/, " ").strip})"
          normalized_body = func.body(clean).gsub(/\s+/, " ").strip
          fingerprints[func.name] = Digest::SHA256.hexdigest("#{normalized_sig} #{normalized_body}")
        end

        ShaderMetrics.new(
          path: path,
          shader_type: shader_type,
          lines: lines,
          bytes: bytes,
          render_modes: render_modes,
          stencil_modes: stencil_modes,
          uniforms: total_uniforms,
          instance_uniforms: instance_uniforms,
          uniform_names: uniform_names,
          global_uniform_names: global_uniform_names,
          samplers: samplers,
          sampler3d_count: sampler3d_count,
          varyings: varyings,
          loops: loops,
          max_loop_iterations: max_loop_iter,
          max_nested_loop_product: max_nested_prod,
          discards: discards,
          uses_depth_texture: uses_depth_texture,
          uses_screen_texture: uses_screen_texture,
          uses_stencil: uses_stencil,
          uses_depth_test_inverted: uses_depth_test_inverted,
          uses_hdr_output_clamp: uses_hdr_output_clamp,
          use_baked_flags: use_baked_flags,
          helper_functions: helper_names,
          helper_fingerprints: fingerprints
        )
      end

      private HDR_CLAMP_RE = /\b(?:EMISSION|COLOR)(?:\.(?:[rgba]{1,4}|[xyz]{1,3}))?\s*=\s*clamp\s*\([^;]*,\s*(?:vec[34]\(\s*)?0(?:\.0*)?f?\s*\)?\s*,\s*(?:vec[34]\(\s*)?1(?:\.0*)?f?\s*\)?\s*\)/m

      private def self.detect_hdr_output_clamp?(clean : String) : Bool
        clean.matches?(HDR_CLAMP_RE)
      end

      private def self.extract_int_constants(clean : String) : Hash(String, Int32)
        consts = {} of String => Int32
        clean.scan(/\bconst\s+int\s+([A-Za-z_]\w*)\s*=\s*(-?\d+)\s*;/) do |m|
          if val = m[2].to_i32?
            consts[m[1]] = val
          end
        end
        consts
      end

      private def self.analyze_loops(clean : String, consts : Hash(String, Int32)) : {Int32, Int32, Int32}
        loop_count = 0
        max_single = 0
        max_product = 0

        # Stack of {brace_depth, loop_iters}
        loop_stack = [] of {Int32, Int32}
        pending_iters : Int32? = nil

        n = clean.size
        depth = 0
        in_str = false
        i = 0

        while i < n
          c = clean[i]
          if in_str
            if c == '\\' && i + 1 < n
              i += 2
              next
            elsif c == '"'
              in_str = false
            end
            i += 1
            next
          end

          if c == '"'
            in_str = true
            i += 1
            next
          end

          if c == 'f' && i + 3 < n && clean[i, 3] == "for"
            prev_ok = (i == 0) || !ident_char?(clean[i - 1])
            after_pos = i + 3
            if prev_ok
              j = after_pos
              while j < n && clean[j].ascii_whitespace?
                j += 1
              end
              if j < n && clean[j] == '('
                if close_p = Parser.find_matching_delimiter(clean, j, '(', ')')
                  header = clean[(j + 1)...close_p]
                  iters = parse_loop_iterations(header, consts)
                  loop_count += 1
                  max_single = iters if iters > max_single
                  pending_iters = iters
                  i = close_p + 1
                  next
                end
              end
            end
          end

          if c == '{'
            depth += 1
            if pit = pending_iters
              loop_stack << {depth, pit}
              prod = loop_stack.reduce(1) { |acc, item| acc * item[1] }
              max_product = prod if prod > max_product
              pending_iters = nil
            end
          elsif c == '}'
            while !loop_stack.empty? && loop_stack.last[0] >= depth
              loop_stack.pop
            end
            depth = Math.max(0, depth - 1)
          elsif c == ';' && pending_iters
            # Single-statement body without braces
            pit = pending_iters
            prod = loop_stack.reduce(1) { |acc, item| acc * item[1] } * pit
            max_product = prod if prod > max_product
            pending_iters = nil
          end

          i += 1
        end

        {loop_count, max_single, max_product}
      end

      private def self.parse_loop_iterations(header : String, consts : Hash(String, Int32)) : Int32
        parts = header.split(';')
        return 1 unless parts.size == 3

        init_s = parts[0].strip
        cond_s = parts[1].strip

        start_val = 0
        if m_init = init_s.match(/=\s*(-?\d+)\z/)
          start_val = m_init[1].to_i32? || 0
        elsif m_init_id = init_s.match(/=\s*([A-Za-z_]\w*)\z/)
          start_val = consts[m_init_id[1]]? || 0
        end

        if m_cond = cond_s.match(/(<=|<)\s*(-?\d+|[A-Za-z_]\w*)/)
          op = m_cond[1]
          bound_tok = m_cond[2]
          bound_val = bound_tok.to_i32? || consts[bound_tok]?
          if b = bound_val
            span = b - start_val + (op == "<=" ? 1 : 0)
            return Math.max(1, span)
          end
        end

        1
      end

      private def self.ident_char?(c : Char) : Bool
        c.ascii_alphanumeric? || c == '_'
      end
    end
  end
end
