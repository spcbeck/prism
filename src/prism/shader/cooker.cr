require "json"
require "luster"
require "./parser"

module Prism
  module Shader
    struct CookOptions
      property include_paths : Array(String)
      property defines : Hash(String, String)
      property specialize_uniforms : Hash(String, Bool)
      property? strip_dead_helpers : Bool
      property? minify : Bool

      def initialize(
        @include_paths : Array(String) = [] of String,
        @defines : Hash(String, String) = {} of String => String,
        @specialize_uniforms : Hash(String, Bool) = {} of String => Bool,
        @strip_dead_helpers : Bool = true,
        @minify : Bool = false,
      )
      end
    end

    struct CookResult
      include JSON::Serializable

      getter source_path : String
      getter output_path : String
      getter original_lines : Int32
      getter cooked_lines : Int32
      getter original_bytes : Int64
      getter cooked_bytes : Int64
      getter folded_uniforms : Array(String)
      getter stripped_helpers : Array(String)

      def initialize(
        @source_path : String,
        @output_path : String,
        @original_lines : Int32,
        @cooked_lines : Int32,
        @original_bytes : Int64,
        @cooked_bytes : Int64,
        @folded_uniforms : Array(String),
        @stripped_helpers : Array(String),
      )
      end
    end

    module Cooker
      LOCAL_DECL_RE = /\A\s*(?:(?:const|highp|mediump|lowp)\s+)*(?:float|int|uint|bool|vec[234]|ivec[234]|uvec[234]|bvec[234]|mat[234])\s+[A-Za-z_]\w*\b/

      def self.cook_file(
        source_path : String,
        output_path : String,
        options : CookOptions = CookOptions.new,
      ) : CookResult
        raise ShaderError.new("Shader source file not found: '#{source_path}'") unless File.file?(source_path)
        raw = File.read(source_path)
        cooked, folded, stripped = cook_source(raw, source_path: File.expand_path(source_path), options: options)

        Luster.atomic_write(output_path, &.print(cooked))

        CookResult.new(
          source_path: File.expand_path(source_path),
          output_path: File.expand_path(output_path),
          original_lines: raw.lines.size,
          cooked_lines: cooked.lines.size,
          original_bytes: raw.bytesize.to_i64,
          cooked_bytes: cooked.bytesize.to_i64,
          folded_uniforms: folded,
          stripped_helpers: stripped
        )
      end

      def self.cook_source(
        src : String,
        source_path : String = "<memory>",
        options : CookOptions = CookOptions.new,
      ) : {String, Array(String), Array(String)}
        included_once = Set(String).new
        active_stack = Set(String).new
        text = resolve_includes(src, File.dirname(source_path), options.include_paths, included_once, active_stack)
        text = apply_defines(text, options.defines) unless options.defines.empty?

        folded = [] of String
        options.specialize_uniforms.each do |flag, value|
          if fold_flag?(text, flag)
            text = specialize_uniform(text, flag, value)
            folded << flag
          end
        end

        stripped = [] of String
        if options.strip_dead_helpers?
          text, stripped = strip_dead_helpers(text)
        end

        if options.minify?
          text = minify_source(text)
        else
          text = text.gsub(/\n{3,}/, "\n\n")
        end

        text = text.rstrip + "\n" unless text.empty?
        {text, folded, stripped}
      end

      private def self.resolve_includes(
        src : String,
        base_dir : String,
        include_paths : Array(String),
        included_once : Set(String),
        active_stack : Set(String),
      ) : String
        lines = src.split('\n', remove_empty: false)
        out = [] of String

        lines.each do |line|
          if m = line.match(/\A\s*#include\s+"([^"]+)"\s*\r?\z/)
            rel = m[1]
            resolved = find_include_file(rel, base_dir, include_paths)
            if active_stack.includes?(resolved)
              raise ShaderError.new("Circular #include detected for '#{rel}' (#{resolved})")
            end
            next if included_once.includes?(resolved)

            included_once << resolved
            active_stack << resolved
            inc_src = File.read(resolved)
            expanded = resolve_includes(inc_src, File.dirname(resolved), include_paths, included_once, active_stack)
            active_stack.delete(resolved)
            out << expanded.rstrip('\n')
          else
            out << line
          end
        end

        out.join('\n')
      end

      private def self.find_include_file(rel : String, base_dir : String, include_paths : Array(String)) : String
        candidates = [File.expand_path(rel, base_dir)]
        include_paths.each do |dir|
          candidates << File.expand_path(rel, dir)
        end
        candidates.each do |cand|
          return cand if File.file?(cand)
        end
        raise ShaderError.new("Unable to resolve #include \"#{rel}\" (searched: #{candidates.join(", ")})")
      end

      private def self.apply_defines(src : String, defines : Hash(String, String)) : String
        out = src
        defines.each do |key, val|
          esc = Regex.escape(key)
          if out.matches?(/^\s*#define\s+#{esc}\b/m)
            out = out.gsub(/^(\s*#define\s+#{esc})\b[^\n]*/m, "\\1 #{val}")
          elsif out.matches?(/^(\s*const\s+(?:int|uint|float|bool)\s+#{esc}\s*=\s*)[^;]+(;)/m)
            out = out.gsub(/^(\s*const\s+(?:int|uint|float|bool)\s+#{esc}\s*=\s*)[^;]+(;)/m, "\\1#{val}\\2")
          else
            # Inject #define right after shader_type/render_mode/stencil_mode header if present, else at top
            if m = out.match(/\A((?:\s*(?:shader_type|render_mode|stencil_mode)\s+[^\n]+\n)+)/)
              out = "#{m[1]}#define #{key} #{val}\n#{out[m[1].size..]}"
            else
              out = "#define #{key} #{val}\n#{out}"
            end
          end
        end
        out
      end

      private def self.fold_flag?(src : String, flag : String) : Bool
        esc = Regex.escape(flag)
        Parser.strip_comments(src).matches?(/\b#{esc}\b/)
      end

      private def self.specialize_uniform(src : String, flag : String, value : Bool) : String
        esc = Regex.escape(flag)
        decl_re = /^[ \t]*uniform\s+bool\s+#{esc}\s*(?:=\s*(?:true|false)\s*)?;\s*\r?\n?/m
        text = fold_if_blocks(src, flag, value)
        text = fold_ternaries(text, flag, value)
        remaining = Parser.strip_comments(text).gsub(decl_re, "")
        return text if remaining.matches?(/\b#{esc}\b/)
        text.gsub(decl_re, "")
      end

      private def self.fold_if_blocks(src : String, flag : String, value : Bool) : String
        esc = Regex.escape(flag)
        pattern = /\bif\s*\(\s*(!\s*)?#{esc}\s*\)\s*\{/
        text = src

        loop do
          clean = Parser.strip_comments(text)
          match = pattern.match(clean)
          break unless match

          if_start = match.begin
          open_brace = match.end - 1
          close_brace = Parser.find_matching_delimiter(clean, open_brace, '{', '}')
          break unless close_brace

          negated = !match[1]?.nil?
          cond = negated ? !value : value
          then_raw = text[(open_brace + 1)...close_brace]
          indent = line_indent_at(text, if_start)
          prev_else = clean[0...if_start].match(/\belse[ \t\r\n]+\z/)

          # Check for trailing `else if` / `else`
          after_if = close_brace + 1
          rest_clean = clean[after_if..]
          if prev_else
            prev_else_start = prev_else.begin
            if m_else_if = rest_clean.match(/\A\s*else\s+(?=if\s*\()/)
              if cond
                chain_end = skip_else_chain(clean, after_if + m_else_if.end)
                replacement = format_kept_block(then_raw, indent, force_braces: true)
                text = text[0...prev_else_start] + "else " + replacement + text[chain_end..]
              else
                if_pos = after_if + m_else_if.end
                text = text[0...if_start] + text[if_pos..].lstrip(" \t")
              end
            elsif m_else = rest_clean.match(/\A\s*else\s*\{/)
              else_open = after_if + m_else.end - 1
              else_close = Parser.find_matching_delimiter(clean, else_open, '{', '}')
              break unless else_close

              else_raw = text[(else_open + 1)...else_close]
              kept = cond ? then_raw : else_raw
              replacement = format_kept_block(kept, indent, force_braces: true)
              text = text[0...prev_else_start] + "else " + replacement + text[(else_close + 1)..]
            else
              if cond
                replacement = format_kept_block(then_raw, indent, force_braces: true)
                text = text[0...prev_else_start] + "else " + replacement + text[(close_brace + 1)..]
              else
                cut_start = trim_horizontal_ws_before(text, prev_else_start)
                cut_end = (cut_start == 0 || text[cut_start - 1] == '\n') ? consume_trailing_newline(text, close_brace + 1) : (close_brace + 1)
                text = text[0...cut_start] + text[cut_end..]
              end
            end
          elsif m_else_if = rest_clean.match(/\A\s*else\s+(?=if\s*\()/)
            if cond
              # Skip remaining else-if / else chain
              chain_end = skip_else_chain(clean, after_if + m_else_if.end)
              replacement = format_kept_block(then_raw, indent)
              text = text[0...if_start] + replacement + text[chain_end..]
            else
              # Drop `if (...) { ... } else `, leaving `if (...)` next
              if_pos = after_if + m_else_if.end
              text = text[0...if_start] + text[if_pos..].lstrip(" \t")
            end
          elsif m_else = rest_clean.match(/\A\s*else\s*\{/)
            else_open = after_if + m_else.end - 1
            else_close = Parser.find_matching_delimiter(clean, else_open, '{', '}')
            break unless else_close

            else_raw = text[(else_open + 1)...else_close]
            kept = cond ? then_raw : else_raw
            replacement = format_kept_block(kept, indent)
            text = text[0...if_start] + replacement + text[(else_close + 1)..]
          else
            if cond
              replacement = format_kept_block(then_raw, indent)
              text = text[0...if_start] + replacement + text[(close_brace + 1)..]
            else
              cut_start = line_start_at(text, if_start)
              cut_end = consume_trailing_newline(text, close_brace + 1)
              text = text[0...cut_start] + text[cut_end..]
            end
          end
        end

        text
      end

      private def self.skip_else_chain(clean : String, if_pos : Int32) : Int32
        pos = if_pos
        loop do
          paren_open = clean.index('(', pos)
          break unless paren_open
          paren_close = Parser.find_matching_delimiter(clean, paren_open, '(', ')')
          break unless paren_close

          after_cond = paren_close + 1
          rest_cond = clean[after_cond..]
          if m_brace = rest_cond.match(/\A\s*\{/)
            brace_open = after_cond + m_brace.end - 1
            brace_close = Parser.find_matching_delimiter(clean, brace_open, '{', '}')
            break unless brace_close
            pos = brace_close + 1
          else
            pos = scan_statement_end(clean, after_cond)
          end

          rest = clean[pos..]
          if m_ei = rest.match(/\A\s*else\s+(?=if\s*\()/)
            pos += m_ei.end
          elsif m_e = rest.match(/\A\s*else\s*\{/)
            e_open = pos + m_e.end - 1
            e_close = Parser.find_matching_delimiter(clean, e_open, '{', '}')
            pos = e_close ? e_close + 1 : pos
            break
          elsif m_be = rest.match(/\A\s*else\b/)
            pos = scan_statement_end(clean, pos + m_be.end)
            break
          else
            break
          end
        end
        pos
      end

      private def self.scan_statement_end(clean : String, start_idx : Int32) : Int32
        paren = 0
        bracket = 0
        brace = 0
        i = start_idx
        n = clean.size
        while i < n
          case clean[i]
          when '(' then paren += 1
          when ')' then paren -= 1 if paren > 0
          when '[' then bracket += 1
          when ']' then bracket -= 1 if bracket > 0
          when '{' then brace += 1
          when '}'
            if brace > 0
              brace -= 1
              return i + 1 if brace == 0 && paren == 0 && bracket == 0
            end
          when ';'
            return i + 1 if paren == 0 && bracket == 0 && brace == 0
          end
          i += 1
        end
        n
      end

      private def self.trim_horizontal_ws_before(text : String, idx : Int32) : Int32
        i = idx
        while i > 0 && (text[i - 1] == ' ' || text[i - 1] == '\t')
          i -= 1
        end
        i
      end

      private def self.fold_ternaries(src : String, flag : String, value : Bool) : String
        esc = Regex.escape(flag)
        tern_re = /(!\s*)?\b#{esc}\b\s*\?/
        text = src

        loop do
          clean = Parser.strip_comments(text)
          found = find_next_ternary(clean, tern_re)
          break unless found

          match_start, q_pos, negated = found
          colon_pos = find_ternary_colon(clean, q_pos + 1)
          break unless colon_pos

          false_end = find_ternary_false_end(clean, colon_pos + 1)
          cond = negated ? !value : value
          expr = cond ? text[(q_pos + 1)...colon_pos].strip : text[(colon_pos + 1)...false_end].strip
          text = text[0...match_start] + expr + text[false_end..]
        end

        text
      end

      private def self.find_next_ternary(clean : String, tern_re : Regex) : {Int32, Int32, Bool}?
        offset = 0
        loop do
          match = tern_re.match(clean, offset)
          break unless match
          start_idx = match.begin
          if start_idx > 0 && (clean[start_idx - 1].ascii_alphanumeric? || clean[start_idx - 1] == '_' || clean[start_idx - 1] == '.')
            offset = match.end
            next
          end
          negated = !match[1]?.nil?
          q_pos = match.end - 1
          return {start_idx, q_pos, negated}
        end
        nil
      end

      private def self.find_ternary_colon(clean : String, start_idx : Int32) : Int32?
        paren = 0
        bracket = 0
        brace = 0
        nested_tern = 0
        i = start_idx
        n = clean.size

        while i < n
          c = clean[i]
          case c
          when '(' then paren += 1
          when ')' then paren -= 1
          when '[' then bracket += 1
          when ']' then bracket -= 1
          when '{' then brace += 1
          when '}' then brace -= 1
          when '?'
            nested_tern += 1 if paren == 0 && bracket == 0 && brace == 0
          when ':'
            if paren == 0 && bracket == 0 && brace == 0
              return i if nested_tern == 0
              nested_tern -= 1
            end
          when ';'
            return if paren == 0 && bracket == 0 && brace == 0
          end
          i += 1
        end
        nil
      end

      private def self.find_ternary_false_end(clean : String, start_idx : Int32) : Int32
        paren = 0
        bracket = 0
        brace = 0
        i = start_idx
        n = clean.size

        while i < n
          c = clean[i]
          case c
          when '(' then paren += 1
          when ')'
            return i if paren == 0
            paren -= 1
          when '[' then bracket += 1
          when ']'
            return i if bracket == 0
            bracket -= 1
          when '{' then brace += 1
          when '}'
            return i if brace == 0
            brace -= 1
          when ';', ','
            return i if paren == 0 && bracket == 0 && brace == 0
          end
          i += 1
        end
        n
      end

      private def self.strip_dead_helpers(src : String) : {String, Array(String)}
        text = src
        removed = [] of String

        loop do
          clean = Parser.strip_comments(text)
          fns = Parser.extract_functions(clean)
          calls_chars = clean.chars
          fns.each do |func|
            header_end = clean.index('{', func.start_idx) || func.end_idx
            (func.start_idx...header_end).each { |idx| calls_chars[idx] = ' ' }
          end
          calls_text = calls_chars.join
          fn_names_esc = fns.map(&.name).uniq!
          fn_names_esc.each do |fname|
            esc = Regex.escape(fname)
            calls_text = calls_text.gsub(/^[ \t]*(?:[A-Za-z_]\w*\s+)+#{esc}\s*\([^;{]*\)\s*;/m) { |m_str| m_str.chars.map { |ch| ch == '\n' ? '\n' : ' ' }.join }
          end

          dead = [] of FunctionDef
          fns.each do |func|
            next if Parser::ENTRYPOINTS.includes?(func.name)
            call_re = /\b#{Regex.escape(func.name)}\s*\(/
            before = calls_text[0...func.start_idx]
            after = calls_text[func.end_idx..]
            if !before.matches?(call_re) && !after.matches?(call_re)
              dead << func
            end
          end

          break if dead.empty?

          dead.reverse_each do |func|
            removed << func.name
            cut_start = func.start_idx
            while cut_start > 0 && (text[cut_start - 1] == ' ' || text[cut_start - 1] == '\t')
              cut_start -= 1
            end
            at_line_start = cut_start == 0 || text[cut_start - 1] == '\n'
            cut_end = at_line_start ? consume_trailing_newline(text, func.end_idx) : func.end_idx
            text = text[0...cut_start] + text[cut_end..]
          end
        end

        {text, removed.uniq}
      end

      private def self.minify_source(src : String) : String
        clean = Parser.strip_comments(src)
        lines = clean.lines.map(&.rstrip).reject(&.empty?)
        lines.join('\n')
      end

      private def self.format_kept_block(raw_body : String, target_indent : String, force_braces : Bool = false) : String
        trimmed = raw_body.strip("\r\n")
        return (force_braces ? "{}" : "") if trimmed.strip.empty?

        lines = trimmed.split('\n')
        has_local_decl = force_braces || lines.any?(&.matches?(LOCAL_DECL_RE))
        dedented = dedent_lines(lines, target_indent)

        if has_local_decl
          "{\n#{dedented.map { |line| line.empty? ? "" : "#{target_indent}\t#{line.lstrip(" \t")}" }.join('\n')}\n#{target_indent}}"
        else
          dedented.join('\n')
        end
      end

      private def self.dedent_lines(lines : Array(String), target_indent : String) : Array(String)
        non_empty = lines.reject(&.strip.empty?)
        return lines if non_empty.empty?

        lines.each_with_index.map do |line, idx|
          next "" if line.strip.empty?
          stripped_one = if line.starts_with?("#{target_indent}\t")
                           "#{target_indent}#{line[(target_indent.size + 1)..]}"
                         elsif line.starts_with?("#{target_indent}  ")
                           "#{target_indent}#{line[(target_indent.size + 2)..]}"
                         elsif line.starts_with?("\t")
                           line[1..]
                         else
                           line
                         end
          idx == 0 ? stripped_one.lstrip(" \t") : stripped_one
        end.to_a
      end

      private def self.line_indent_at(text : String, pos : Int32) : String
        ls = line_start_at(text, pos)
        prefix = text[ls...pos]
        prefix.chars.all? { |ch| ch == ' ' || ch == '\t' } ? prefix : ""
      end

      private def self.line_start_at(text : String, pos : Int32) : Int32
        return 0 if pos <= 0
        idx = text.rindex('\n', pos - 1)
        idx ? idx + 1 : 0
      end

      private def self.consume_trailing_newline(text : String, pos : Int32) : Int32
        p = pos
        while p < text.size && (text[p] == ' ' || text[p] == '\t' || text[p] == '\r')
          p += 1
        end
        p += 1 if p < text.size && text[p] == '\n'
        p
      end
    end
  end
end
