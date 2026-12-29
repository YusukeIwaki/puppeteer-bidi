# frozen_string_literal: true
# rbs_inline: enabled

module Puppeteer
  module Bidi
    class DeviceRequestPrompt
      Device = Struct.new(:id, :name)
      attr_reader :devices

      def initialize(context, event)
        @context = context
        @id = event.fetch("prompt")
        @devices = event.fetch("devices").map do |device|
          Device.new(device.fetch("id"), device["name"] || "UNKNOWN")
        end
      end

      def select(device)
        @context.handle_device_prompt(@id, device.id).wait
      end

      def cancel
        @context.handle_device_prompt(@id).wait
      end

      def wait_for_device(*)
        raise UnsupportedOperationError
      end
    end
  end
end
