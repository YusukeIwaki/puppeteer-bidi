# frozen_string_literal: true
# rbs_inline: enabled

module Puppeteer
  module Bidi
    class WebWorker
      attr_reader :realm, :frame

      def initialize(frame, realm)
        @frame = frame
        @realm = realm
        @execution = FrameRealm.new(frame, realm)
        @events = Core::EventEmitter.new
        realm.once(:destroyed) { @events.dispose }
      end

      def evaluate(script, *args)
        @execution.evaluate(script, *args)
      end

      def evaluate_handle(script, *args)
        @execution.evaluate_handle(script, *args)
      end

      def on(event, &block)
        @events.on(event, &block)
        self
      end

      def once(event, &block)
        @events.once(event, &block)
        self
      end

      def off(event, &block)
        @events.off(event, &block)
        self
      end

      def emit(event, value)
        @events.emit(event, value)
      end
    end
  end
end
