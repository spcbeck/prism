module Prism
  module Shader
    struct FunctionDef
      getter name : String
      getter return_type : String
      getter params : String
      getter start_idx : Int32
      getter end_idx : Int32
      getter body_start : Int32
      getter body_end : Int32

      def initialize(
        @name : String,
        @return_type : String,
        @params : String,
        @start_idx : Int32,
        @end_idx : Int32,
        @body_start : Int32,
        @body_end : Int32,
      )
      end

      def body(source : String) : String
        return "" if @body_end <= @body_start + 1
        source[(@body_start + 1)...@body_end]
      end
    end

    # Lightweight lexical & balanced-delimiter scanner for Godot `.gdshader` and GLSL files.
    module Parser
      ENTRYPOINTS = Set{"vertex", "fragment", "light", "sky", "start", "process", "main"}
      KEYWORDS    = Set{"if", "else", "for", "while", "switch", "case", "return", "struct", "uniform", "varying", "const"}

      # Replaces `//` and `/* ... */` comments with spaces while preserving line breaks, string literals, and `Char` indices.
      def self.strip_comments(src : String) : String
        chars = src.chars
        len = chars.size
        out = IO::Memory.new(src.bytesize)
        i = 0

        while i < len
          ch = chars[i]
          if ch == '"'
            out << ch
            i += 1
            while i < len
              c2 = chars[i]
              out << c2
              i += 1
              if c2 == '\\' && i < len
                out << chars[i]
                i += 1
              elsif c2 == '"'
                break
              end
            end
          elsif ch == '/' && i + 1 < len && chars[i + 1] == '/'
            out << "  "
            i += 2
            while i < len && chars[i] != '\n'
              out << ' '
              i += 1
            end
          elsif ch == '/' && i + 1 < len && chars[i + 1] == '*'
            out << "  "
            i += 2
            while i < len
              if chars[i] == '*' && i + 1 < len && chars[i + 1] == '/'
                out << "  "
                i += 2
                break
              elsif chars[i] == '\n'
                out << '\n'
                i += 1
              else
                out << ' '
                i += 1
              end
            end
          else
            out << ch
            i += 1
          end
        end

        out.to_s
      end

      # Finds matching closing delimiter for `open_char` starting at `open_idx`.
      # Returns the byte/char index of the matching close char, or `nil` if unbalanced.
      # Operates on comment-stripped ASCII/UTF-8 string via `char_at` indices when ASCII,
      # or String#byte_slice? — let's use String::CharIndex via char index or safe byte/char scan.
      def self.find_matching_delimiter(src : String, open_idx : Int32, open_ch : Char, close_ch : Char) : Int32?
        return if open_idx < 0 || open_idx >= src.size
        return unless src[open_idx] == open_ch

        depth = 0
        i = open_idx
        n = src.size
        in_str = false

        while i < n
          c = src[i]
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
          elsif c == open_ch
            depth += 1
          elsif c == close_ch
            depth -= 1
            return i if depth == 0
          end
          i += 1
        end

        nil
      end

      # Extracts top-level (brace depth 0) function definitions from a comment-stripped shader string.
      def self.extract_functions(clean_src : String) : Array(FunctionDef)
        defs = [] of FunctionDef
        n = clean_src.size
        depth = 0
        in_str = false
        stmt_start = 0
        i = 0

        while i < n
          c = clean_src[i]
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

          if depth == 0 && (c == ';' || c == '#')
            if c == '#'
              nl = clean_src.index('\n', i)
              i = nl ? nl + 1 : n
            else
              i += 1
            end
            stmt_start = i
            next
          elsif c == '{'
            if depth == 0
              header = clean_src[stmt_start...i].strip
              if m = header.match(/\A([A-Za-z_]\w*)\s+([A-Za-z_]\w*)\s*\((.*)\)\z/m)
                ret_type = m[1]
                fn_name = m[2]
                params = m[3]
                unless KEYWORDS.includes?(ret_type) || KEYWORDS.includes?(fn_name)
                  if close_brace = find_matching_delimiter(clean_src, i, '{', '}')
                    fn_start = stmt_start
                    while fn_start < i && clean_src[fn_start].ascii_whitespace?
                      fn_start += 1
                    end
                    defs << FunctionDef.new(
                      name: fn_name,
                      return_type: ret_type,
                      params: params,
                      start_idx: fn_start,
                      end_idx: close_brace + 1,
                      body_start: i,
                      body_end: close_brace
                    )
                    i = close_brace + 1
                    stmt_start = i
                    next
                  end
                end
              end
            end
            depth += 1
          elsif c == '}'
            depth = Math.max(0, depth - 1)
            stmt_start = i + 1 if depth == 0
          end
          i += 1
        end

        defs
      end
    end
  end
end
