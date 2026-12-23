# frozen_string_literal: true

module Ecosystem
  class Conda
    # The largest indexes contain hundreds of MB of JSON. Keep only the current build.
    class Repodata < Oj::ScHandler
      def initialize(&block)
        @emit = block
        @depth = 0
      end

      def hash_start
        @depth += 1
        {} if @depth == 3
      end

      def hash_key(key)
        @packages = %w[packages packages.conda].include?(key) if @depth == 1
        key
      end

      def hash_set(hash, key, value)
        if @depth == 3
          hash[key] = value
        elsif @depth == 2 && @packages && key.end_with?('.conda', '.tar.bz2') && value.is_a?(Hash)
          @emit.call(key, value)
        elsif @depth == 1 && %w[packages packages.conda].include?(key)
          @found = true
        end
      end

      def hash_end
        @depth -= 1
      end

      def array_start
        [] if @depth == 3
      end

      def array_append(array, value)
        array << value if array
      end

      def parse(io)
        Oj.sc_parse(self, io)
        raise 'Missing Conda package index' unless @found && @depth.zero?
      end
    end
  end
end
