# frozen_string_literal: true

require "strscan"

module Ecosystem
  class Luarocks
    # Read data declarations only. Rockspecs can also contain arbitrary Lua, including build functions.
    # Values set inside if, do and function blocks are not read.
    class Rockspec
      FIELDS = %w[package version description source dependencies build_dependencies test_dependencies
                  external_dependencies supported_platforms rockspec_format].freeze
      CLOSERS = { "{" => "}", "(" => ")", "[" => "]", "function" => "end", "if" => "end",
                  "do" => "end", "repeat" => "until" }.freeze
      ESCAPES = { "n" => "\n", "r" => "\r", "t" => "\t", "a" => "\a", "b" => "\b",
                  "f" => "\f", "v" => "\v", "\n" => "\n", "\\" => "\\", '"' => '"', "'" => "'" }.freeze
      Literal = Data.define(:value)
      class Invalid < StandardError; end

      def initialize(body)
        @body = body
      end

      def parse
        raise Invalid if @body.bytesize > 1.megabyte

        @input = StringScanner.new(@body.b.gsub(/\r\n?/, "\n"))
        @remaining = 2.megabytes
        @locals = {}
        @fields = {}
        @token = next_token
        @following = next_token
        while @token
          local = accept("local")
          if accept(".")
            advance
          elsif FIELDS.include?(@token) && [".", "["].include?(@following)
            target = reference(advance)
            raise Invalid unless target.is_a?(Hash)

            accept(".")
            key = field_key
            target[key] = value(1)
            target.delete(key) if target[key].nil?
            check_expression
          elsif @token.is_a?(String) && @token.match?(/\A[a-zA-Z_]\w*\z/) && !CLOSERS.key?(@token)
            declaration(local)
          else
            skip_group
          end
        end
        @fields.slice(*FIELDS).compact.to_h do |name, data|
          # Lua uses the same empty table for lists and maps.
          map = data == {} && %w[description source external_dependencies].include?(name)
          [name, map ? data : shape(data)]
        end
      rescue Invalid, RangeError
        nil
      end

      def reference(token)
        token.is_a?(Literal) ? token.value : @locals.fetch(token) { @fields[token] }
      end

      def declaration(local)
        names = [advance]
        names << advance while accept(",")
        return unless accept("=")

        unless reference(@token).is_a?(String)
          if local
            names.each { |name| @locals[name] = nil }
            return
          end
          return unless names.any? { |name| FIELDS.include?(name) || @fields.key?(name) || @locals.key?(name) }
        end

        values = names.each_index.map do |i|
          expect(",") if i.positive?
          value(0)
        end
        check_expression
        names.zip(values).each do |name, data|
          target = local || @locals.key?(name) ? @locals : @fields
          target[name] = data
        end
      end

      def check_expression
        raise Invalid if %w[and or : . (].include?(@token)
      end

      def next_token
        until @input.eos?
          next if @input.skip(/\s+/)
          comment = @input.skip(/--/)
          if @input.scan(/\[(=*)\[/)
            close = "]#{@input[1]}]"
            finish = @input.string.byteindex(close, @input.pos)
            raise Invalid unless finish

            text = @input.string.byteslice(@input.pos...finish).delete_prefix("\n")
            @input.pos = finish + close.bytesize
            next if comment

            return literal(text)
          elsif comment
            @input.skip(/[^\n]*/)
          elsif (quote = @input.scan(/['"]/))
            text = @input.scan(quote == "'" ? /(?:[^'\\\n]++|\\.)*+'/m : /(?:[^"\\\n]++|\\.)*+"/m)
            raise Invalid unless text

            return literal(text.chop.gsub(/\\(\d{1,3}|x\h\h|z\s*|.)/m) do
              escape = Regexp.last_match(1)
              case escape
              when /\A\d/ then escape.to_i.chr(Encoding::BINARY)
              when /\Ax/ then escape[1..].hex.chr
              when /\Az/ then ""
              else ESCAPES.fetch(escape) { raise Invalid }
              end
            end)
          else
            return @input.scan(/[a-zA-Z_]\w*|\.\.|==|./m)
          end
        end
        nil
      end

      def literal(text)
        text.force_encoding(Encoding::UTF_8)
        raise Invalid unless text.valid_encoding? && !text.include?("\0")

        Literal.new(text)
      end

      def advance
        token = @token
        @token, @following = @following, next_token
        token
      end

      def accept(token)
        advance if @token == token
      end

      def expect(token)
        raise Invalid unless accept(token)
      end

      def skip_group
        stack = []
        loop do
          token = advance
          raise Invalid unless token
          if CLOSERS.key?(token)
            stack << CLOSERS[token]
          elsif token == stack.last
            stack.pop
          end
          break if stack.empty?
        end
      end

      def value(depth)
        raise Invalid if depth > 32
        return table(depth + 1) if accept("{")
        return if accept("nil")

        string
      end

      def string
        result = +""
        loop do
          part = reference(advance)
          raise Invalid unless part.is_a?(String)
          @remaining -= part.bytesize
          raise Invalid if @remaining.negative?

          result << part
          break unless accept("..")
        end
        result
      end

      def field_key
        if accept("[")
          key = string
          expect("]")
        else
          key = advance
          raise Invalid unless key.is_a?(String) && key.match?(/\A[a-zA-Z_]\w*\z/)
        end
        expect("=")
        key
      end

      def table(depth)
        entries = {}
        index = 0
        until accept("}")
          if @token == "[" || (@token.is_a?(String) && @following == "=")
            key = field_key
          else
            key = index += 1
          end
          entries[key] = value(depth)
          raise Invalid unless @token == "}" || accept(",") || accept(";")
        end
        entries.compact
      end

      # Later statements can add or remove fields, so lists are told from maps when everything is read.
      def shape(data)
        return data unless data.is_a?(Hash)

        data = data.transform_values { |entry| shape(entry) }
        data.keys == [*1..data.size] ? data.values : data.transform_keys(&:to_s)
      end
    end
  end
end
