# frozen_string_literal: true
# rbs_inline: enabled

module Puppeteer
  module Bidi
    module Target
      # @rbs return: bool
      def unloaded?
        false
      end

      # @rbs return: void
      def close
        raise UnsupportedOperationError
      end
    end

    class BrowserTarget
      include Target

      # @rbs browser: Browser
      # @rbs logger: (^(String) -> (^(untyped) -> void)?)? -- Logger factory
      # @rbs return: void
      def initialize(browser, logger)
        @browser = browser
        @logger = logger
      end

      # @rbs return: nil
      def page
        nil
      end

      # @rbs return: nil
      def as_page
        nil
      end

      # @rbs return: String
      def url
        ''
      end

      # @rbs return: String
      def type
        'browser'
      end

      # @rbs return: Browser
      def browser
        @browser
      end

      # @rbs return: BrowserContext
      def browser_context
        @browser.default_browser_context
      end
    end

    class PageTarget
      include Target

      # @rbs return: void
      def close
        @page.close
      end

      # @rbs page: Page
      # @rbs logger: (^(String) -> (^(untyped) -> void)?)? -- Logger factory
      # @rbs return: void
      def initialize(page, logger)
        @page = page
        @logger = logger
      end

      # @rbs return: Page
      def page
        @page
      end

      # @rbs return: Page
      def as_page
        @page
      end

      # @rbs return: String
      def url
        @page.url
      end

      # @rbs return: String
      def type
        'page'
      end

      # @rbs return: Browser
      def browser
        @page.browser_context.browser
      end

      # @rbs return: BrowserContext
      def browser_context
        @page.browser_context
      end
    end

    class FrameTarget
      include Target

      # @rbs frame: Frame
      # @rbs logger: (^(String) -> (^(untyped) -> void)?)? -- Logger factory
      # @rbs return: void
      def initialize(frame, logger)
        @frame = frame
        @logger = logger
      end

      # @rbs return: Page
      def page
        @frame.page
      end

      # @rbs return: Page
      def as_page
        @frame.page
      end

      # @rbs return: String
      def url
        @frame.url
      end

      # @rbs return: String
      def type
        'frame'
      end

      # @rbs return: Browser
      def browser
        @frame.browser_context.browser
      end

      # @rbs return: BrowserContext
      def browser_context
        @frame.page.browser_context
      end
    end
  end
end
