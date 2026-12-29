# frozen_string_literal: true
# rbs_inline: enabled

module Puppeteer
  module Bidi
    # Utilities for normalizing HTTP data exposed through the Puppeteer API.
    module HTTPUtils
      # Preserve repeated fields in responses, but combine them for request overrides.
      def self.header_fields(headers, combine: false)
        fields = {}
        headers.each do |name, value|
          key = name.to_s
          values = Array(value).map(&:to_s)
          fields[key] = Array(fields[key]) + values
        end
        fields.each do |key, values|
          value = values.join(", ")
          if combine && (key.match?(/[\r\n]/) || value.match?(/[\r\n]/))
            raise Error, "Invalid header: CRLF characters are not allowed in header names or values (header: \"#{key}\")."
          end
          fields[key] = combine ? value : (values.size == 1 ? values.first : values)
        end
      end

      # Normalize multiline HTTP header values.
      # @rbs name: String -- Lowercase header name
      # @rbs value: String -- Header value
      # @rbs return: String -- Normalized header value
      def self.normalize_header_value(name, value)
        return value unless value.include?("\n")

        separator = name == "set-cookie" ? "\n " : ", "
        value.split("\n").map(&:strip).reject(&:empty?).join(separator)
      end
    end
  end
end
