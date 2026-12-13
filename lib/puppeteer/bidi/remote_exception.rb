# frozen_string_literal: true
# rbs_inline: enabled

module Puppeteer
  module Bidi
    # WebDriver BiDi log entries do not expose a live exception handle or a name.
    class RemoteException
      attr_reader :text, :stack_trace, :name, :handle

      def initialize(text, stack_trace)
        @text = text
        @stack_trace = stack_trace
      end

      def location
        @stack_trace.first || {}
      end
    end
  end
end
