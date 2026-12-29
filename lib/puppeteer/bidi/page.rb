# frozen_string_literal: true
# rbs_inline: enabled

require "base64"
require "fileutils"
require "uri"
require "async/semaphore"

module Puppeteer
  module Bidi
    # Page represents a single page/tab in the browser
    # This is a high-level wrapper around Core::BrowsingContext
    class Page
      UNIT_TO_PIXELS = {
        "px" => 1,
        "in" => 96,
        "cm" => 96.0 / 2.54,
        "mm" => 96.0 / 25.4
      }.freeze
      PAPER_FORMATS = {
        "letter" => {
          "cm" => { width: 21.59, height: 27.94 },
          "in" => { width: 8.5, height: 11 }
        },
        "legal" => {
          "cm" => { width: 21.59, height: 35.56 },
          "in" => { width: 8.5, height: 14 }
        },
        "tabloid" => {
          "cm" => { width: 27.94, height: 43.18 },
          "in" => { width: 11, height: 17 }
        },
        "ledger" => {
          "cm" => { width: 43.18, height: 27.94 },
          "in" => { width: 17, height: 11 }
        },
        "a0" => {
          "cm" => { width: 84.1, height: 118.9 },
          "in" => { width: 33.1102, height: 46.811 }
        },
        "a1" => {
          "cm" => { width: 59.4, height: 84.1 },
          "in" => { width: 23.3858, height: 33.1102 }
        },
        "a2" => {
          "cm" => { width: 42, height: 59.4 },
          "in" => { width: 16.5354, height: 23.3858 }
        },
        "a3" => {
          "cm" => { width: 29.7, height: 42 },
          "in" => { width: 11.6929, height: 16.5354 }
        },
        "a4" => {
          "cm" => { width: 21, height: 29.7 },
          "in" => { width: 8.2677, height: 11.6929 }
        },
        "a5" => {
          "cm" => { width: 14.8, height: 21 },
          "in" => { width: 5.8268, height: 8.2677 }
        },
        "a6" => {
          "cm" => { width: 10.5, height: 14.8 },
          "in" => { width: 4.1339, height: 5.8268 }
        }
      }.freeze

      attr_reader :browsing_context #: Core::BrowsingContext
      attr_reader :browser_context #: BrowserContext
      attr_reader :timeout_settings #: TimeoutSettings
      attr_reader :logger #: (^(String) -> (^(untyped) -> void)?)? -- Logger factory for protocol diagnostics
      attr_reader :logger_explicit #: bool -- Whether the logger was explicitly supplied

      # @rbs browser_context: BrowserContext -- Parent browser context
      # @rbs browsing_context: Core::BrowsingContext -- Associated browsing context
      # @rbs return: void
      def initialize(browser_context, browsing_context)
        @browser_context = browser_context
        @logger = browser_context.logger
        @logger_explicit = browser_context.logger_explicit
        @browsing_context = browsing_context
        @timeout_settings = TimeoutSettings.new
        @emitter = Core::EventEmitter.new
        @pending_requests = Hash.new(0)
        @inflight_requests = 0
        @workers = []
        @file_chooser_waiters = []
        @request_interception_semaphore = Async::Semaphore.new(1)
        @request_handlers = begin
          ObjectSpace::WeakMap.new
        rescue NameError
          {}
        end
        @request_interception = nil
        @auth_interception = nil
        @credentials = nil
      end

      # @rbs return: Array[WebWorker]
      def workers
        @workers.dup
      end

      # @api private
      def add_worker(worker)
        @workers << worker
        emit(:workercreated, worker)
      end

      # @api private
      def remove_worker(worker)
        emit(:workerdestroyed, worker) if @workers.delete(worker)
      end

      # Event emitter delegation methods
      # Following Puppeteer's trustedEmitter pattern

      # Register an event listener
      # @rbs event: Symbol | String -- Event name
      # @rbs &block: (untyped) -> void -- Event handler
      # @rbs return: Page -- This page
      def on(event, &block)
        listener = event.to_sym == :request ? request_listener_for(block) : block
        @emitter.on(event, &listener)
        self
      end

      # Register a one-time event listener
      # @rbs event: Symbol | String -- Event name
      # @rbs &block: (untyped) -> void -- Event handler
      # @rbs return: Page -- This page
      def once(event, &block)
        listener = event.to_sym == :request ? request_listener_for(block) : block
        @emitter.once(event, &listener)
        self
      end

      # Remove an event listener
      # @rbs event: Symbol | String -- Event name
      # @rbs &block: (untyped) -> void -- Event handler to remove
      # @rbs return: Page -- This page
      def off(event, &block)
        if event.to_sym == :request && block
          # WeakMap#delete was added in Ruby 3.3, so we need to handle older versions
          wrapper = @request_handlers[block]
          @emitter.off(event, &(wrapper || block))
        else
          @emitter.off(event, &block)
        end
        self
      end

      # Emit an event to all registered listeners
      # @rbs event: Symbol | String -- Event name
      # @rbs data: untyped -- Event data
      # @rbs return: void
      def emit(event, data = nil)
        track_network_event(event, data)
        @emitter.emit(event, data)
        if %i[console request response requestfinished requestfailed requestservedfromcache].include?(event)
          @browser_context.emit_page_event(event, data)
        end
      end

      # @rbs return: bool -- Whether any network interception is enabled
      def network_interception_enabled?
        !@request_interception.nil? || !@auth_interception.nil?
      end

      # @rbs return: Hash[Symbol, String]?
      def credentials
        @credentials
      end

      # @rbs return: Async::Semaphore -- Serialize request interception handling
      attr_reader :request_interception_semaphore

      # Navigate to a URL
      # @rbs url: String -- URL to navigate to
      # @rbs wait_until: String -- When to consider navigation complete ('load', 'domcontentloaded')
      # @rbs timeout: Numeric? -- Navigation timeout in ms (0 for infinite)
      # @rbs return: HTTPResponse? -- Main response
      # @rbs signal: AbortSignal? -- Cancel this operation
      def goto(url, wait_until: 'load', timeout: nil, signal: nil)
        assert_not_closed

        main_frame.goto(url, wait_until: wait_until, timeout: timeout, signal: signal)
      end

      # @rbs url: String? -- Stylesheet URL
      # @rbs path: String? -- Local CSS path
      # @rbs content: String? -- Inline CSS
      # @rbs return: ElementHandle
      def add_style_tag(url: nil, path: nil, content: nil)
        main_frame.add_style_tag(url: url, path: path, content: content)
      end

      # Set page content
      # @rbs html: String -- HTML content to set
      # @rbs wait_until: String | Array[String] -- Lifecycle events to wait for ('load', 'domcontentloaded')
      # @rbs timeout: Numeric? -- Timeout in ms (0 for infinite)
      # @rbs return: void
      # @rbs signal: AbortSignal? -- Cancel this operation
      def set_content(html, wait_until: 'load', timeout: nil, signal: nil)
        main_frame.set_content(html, wait_until: wait_until, timeout: timeout, signal: signal)
      end

      # Take a screenshot
      # @rbs path: String? -- File path to save screenshot
      # @rbs type: String -- Image type ('png' or 'jpeg')
      # @rbs full_page: bool -- Capture full page
      # @rbs clip: Hash[Symbol, Numeric]? -- Clip region
      # @rbs capture_beyond_viewport: bool -- Capture beyond viewport
      # @rbs return: String -- Base64-encoded image data
      def screenshot(path: nil, type: 'png', full_page: false, clip: nil, capture_beyond_viewport: true)
        browser_context.browser.screenshot_lock.synchronize do
          capture_page_screenshot(path, type, full_page, clip, capture_beyond_viewport)
        end
      end

      def capture_page_screenshot(path, type, full_page, clip, capture_beyond_viewport)
        assert_not_closed

        options = {
          format: {
            type: type == 'jpeg' ? 'image/jpeg' : 'image/png'
          }
        }

        # Handle fullPage screenshot
        if full_page
          # If captureBeyondViewport is false, then we set the viewport to
          # capture the full page. Note this may be affected by on-page CSS and JavaScript.
          unless capture_beyond_viewport
            # Get scroll dimensions
            scroll_dimensions = evaluate(<<~JS)
              (() => {
                const element = document.documentElement;
                return {
                  width: element.scrollWidth,
                  height: element.scrollHeight
                };
              })()
            JS

            # Save original viewport (could be nil)
            original_viewport = viewport

            # If no viewport is set, save current window size
            unless original_viewport
              original_size = evaluate('({ width: window.innerWidth, height: window.innerHeight })')
              original_viewport = { width: original_size['width'].to_i, height: original_size['height'].to_i }
            end

            # Set viewport to full page size while preserving optional emulation flags.
            temporary_viewport = {
              width: scroll_dimensions['width'].to_i,
              height: scroll_dimensions['height'].to_i
            }
            if original_viewport
              temporary_viewport[:device_scale_factor] = original_viewport[:device_scale_factor]
              temporary_viewport[:has_touch] = original_viewport[:has_touch]
              temporary_viewport[:is_mobile] = original_viewport[:is_mobile]
              temporary_viewport[:is_landscape] = original_viewport[:is_landscape]
            end
            set_viewport(
              width: temporary_viewport.fetch(:width),
              height: temporary_viewport.fetch(:height),
              device_scale_factor: temporary_viewport[:device_scale_factor],
              has_touch: temporary_viewport[:has_touch],
              is_mobile: temporary_viewport[:is_mobile],
              is_landscape: temporary_viewport[:is_landscape]
            )

            begin
              # Capture screenshot with viewport origin
              options[:origin] = 'viewport'
              data = @browsing_context.capture_screenshot(**options).wait
            ensure
              # Restore original viewport
              if original_viewport
                set_viewport(
                  width: original_viewport.fetch(:width),
                  height: original_viewport.fetch(:height),
                  device_scale_factor: original_viewport[:device_scale_factor],
                  has_touch: original_viewport[:has_touch],
                  is_mobile: original_viewport[:is_mobile],
                  is_landscape: original_viewport[:is_landscape]
                )
              end
            end

            # Save to file if path is provided
            if path
              dir = File.dirname(path)
              FileUtils.mkdir_p(dir) unless Dir.exist?(dir)
              Bidi.write_binary_file(path, Base64.decode64(data))
            end

            return data
          else
            # Capture full document with origin: document
            options[:origin] = 'document'
          end
        elsif !clip
          # If not fullPage and no clip, force captureBeyondViewport to false
          capture_beyond_viewport = false
        end

        # Add clip region if specified
        if clip
          # Set origin based on captureBeyondViewport (only when clip is specified)
          if capture_beyond_viewport
            options[:origin] = 'document'
          else
            options[:origin] = 'viewport'
          end
          box = clip.dup

          # When captureBeyondViewport is false, convert document coordinates to viewport coordinates
          unless capture_beyond_viewport
            # Get viewport offset
            page_left = evaluate('window.visualViewport.pageLeft')
            page_top = evaluate('window.visualViewport.pageTop')

            # Convert to viewport coordinates
            box = {
              x: clip[:x] - page_left,
              y: clip[:y] - page_top,
              width: clip[:width],
              height: clip[:height]
            }
          end

          clip_x, clip_y, clip_width, clip_height = process_clip(
            clip_x: box[:x],
            clip_y: box[:y],
            clip_width: box[:width],
            clip_height: box[:height],
          )
          options[:clip] = {
            type: 'box',
            x: clip_x,
            y: clip_y,
            width: clip_width,
            height: clip_height
          }
        end

        # Get screenshot data from browsing context
        data = @browsing_context.capture_screenshot(**options).wait

        # Save to file if path is provided
        if path
          # Ensure directory exists
          dir = File.dirname(path)
          FileUtils.mkdir_p(dir) unless Dir.exist?(dir)

          # data is base64 encoded, decode and write
          Bidi.write_binary_file(path, Base64.decode64(data))
        end

        data
      end

      private :capture_page_screenshot

      # Generate a PDF of the page.
      # @rbs path: String? -- File path to save PDF
      # @rbs scale: Numeric? -- Scale of the webpage rendering
      # @rbs display_header_footer: bool? -- Display header and footer
      # @rbs header_template: String? -- HTML template for header
      # @rbs footer_template: String? -- HTML template for footer
      # @rbs print_background: bool? -- Print background graphics
      # @rbs landscape: bool? -- Print in landscape orientation
      # @rbs page_ranges: String? -- Paper ranges to print (e.g. "1-5, 8")
      # @rbs format: String? -- Paper format (e.g. "A4")
      # @rbs width: String | Numeric? -- Paper width
      # @rbs height: String | Numeric? -- Paper height
      # @rbs prefer_css_page_size: bool? -- Prefer CSS @page size
      # @rbs margin: Hash[Symbol, String | Numeric]? -- Paper margins
      # @rbs omit_background: bool? -- Omit background
      # @rbs tagged: bool? -- Generate tagged PDF
      # @rbs outline: bool? -- Generate document outline
      # @rbs timeout: Numeric? -- Timeout in ms (0 disables)
      # @rbs wait_for_fonts: bool? -- Wait for document fonts to load
      # @rbs return: String -- PDF data as binary string
      def pdf(
        path: nil,
        scale: nil,
        display_header_footer: nil,
        header_template: nil,
        footer_template: nil,
        print_background: nil,
        landscape: nil,
        page_ranges: nil,
        format: nil,
        width: nil,
        height: nil,
        prefer_css_page_size: nil,
        margin: nil,
        omit_background: nil,
        tagged: nil,
        outline: nil,
        timeout: nil,
        wait_for_fonts: nil
      )
        assert_not_closed

        timeout_ms = timeout.nil? ? @timeout_settings.timeout : timeout

        options = {
          scale: scale,
          display_header_footer: display_header_footer,
          header_template: header_template,
          footer_template: footer_template,
          print_background: print_background,
          landscape: landscape,
          page_ranges: page_ranges,
          format: format,
          width: width,
          height: height,
          prefer_css_page_size: prefer_css_page_size,
          margin: margin,
          omit_background: omit_background,
          tagged: tagged,
          outline: outline,
          wait_for_fonts: wait_for_fonts
        }.compact

        parsed = parse_pdf_options(options, "cm")
        ranges = parsed[:page_ranges]
        page_ranges = ranges.to_s.split(",").map(&:strip)

        if parsed[:wait_for_fonts]
          if timeout_ms == 0
            main_frame.isolated_realm.evaluate("() => document.fonts.ready")
          else
            begin
              AsyncUtils.async_timeout(timeout_ms, -> do
                main_frame.isolated_realm.evaluate("() => document.fonts.ready")
              end).wait
            rescue Async::TimeoutError
              raise TimeoutError, "Timed out after waiting #{timeout_ms}ms"
            end
          end
        end

        print_options = {
          background: parsed[:print_background],
          margin: parsed[:margin],
          orientation: parsed[:landscape] ? "landscape" : "portrait",
          page: {
            width: parsed[:width],
            height: parsed[:height]
          },
          pageRanges: page_ranges,
          scale: parsed[:scale],
          shrinkToFit: !parsed[:prefer_css_page_size]
        }

        begin
          data = if timeout_ms == 0
                   @browsing_context.print(**print_options).wait
                 else
                   AsyncUtils.async_timeout(timeout_ms, -> do
                     @browsing_context.print(**print_options).wait
                   end).wait
                 end
        rescue Async::TimeoutError
          raise TimeoutError, "Timed out after waiting #{timeout_ms}ms"
        end

        pdf_data = Base64.decode64(data)
        Bidi.write_binary_file(path, pdf_data) if path
        pdf_data
      end

      # Record this page using the WebDriver BiDi screencast commands.
      # Returns a stoppable, pipeable recording.
      # @rbs path: String? -- File path to save the recording to
      # @rbs overwrite: bool? -- Overwrite the output file if it exists
      # @rbs audio: bool? -- Whether to record audio
      # @rbs max_width: Numeric? -- Maximum frame width in pixels
      # @rbs max_height: Numeric? -- Maximum frame height in pixels
      # @rbs frame_rate: Numeric? -- Maximum frame rate in frames per second
      # @rbs fps: Numeric? -- Frame rate alias for frame_rate
      # @rbs return: ScreenRecording -- The running recording
      def record(path: nil, overwrite: nil, audio: nil, max_width: nil, max_height: nil, frame_rate: nil, fps: nil)
        assert_not_closed

        raise Error, "`maxWidth` must be greater than 0." unless max_width.nil? || max_width > 0
        raise Error, "`maxHeight` must be greater than 0." unless max_height.nil? || max_height > 0
        raise Error, "`frameRate` must be greater than 0." unless frame_rate.nil? || frame_rate > 0
        raise Error, "`fps` must be greater than 0." unless fps.nil? || fps > 0

        if path
          dir = File.dirname(path)
          if overwrite == false
            Dir.mkdir(dir)
          else
            FileUtils.mkdir_p(dir) unless Dir.exist?(dir)
          end
        end

        stream = path ? open_record_stream(path, overwrite) : nil

        recording = ScreenRecording.new(
          self,
          {
            path: path,
            overwrite: overwrite,
            audio: audio,
            max_width: max_width,
            max_height: max_height,
            frame_rate: frame_rate,
            fps: fps,
          },
          @logger,
        )

        begin
          recording.start
        rescue => error
          begin
            stream&.close
            recording.stop
          rescue StandardError => stop_error
            @logger&.call(Debug::ERROR)&.call(stop_error.full_message)
          end
          raise error
        end
        recording.pipe(stream) if stream
        recording
      end

      # Evaluate JavaScript in the page context
      # @rbs script: String -- JavaScript code to evaluate
      # @rbs *args: untyped -- Arguments to pass to the script
      # @rbs return: untyped -- Result of evaluation
      def evaluate(script, *args)
        main_frame.evaluate(script, *args)
      end

      # Evaluate JavaScript and return a handle to the result
      # @rbs script: String -- JavaScript code to evaluate
      # @rbs *args: untyped -- Arguments to pass to the script
      # @rbs return: JSHandle -- Handle to the result
      def evaluate_handle(script, *args)
        main_frame.evaluate_handle(script, *args)
      end

      # Query for an element matching the selector
      # @rbs selector: String -- Selector to query
      # @rbs return: ElementHandle? -- Matching element or nil
      def query_selector(selector)
        main_frame.query_selector(selector)
      end

      # Query for all elements matching the selector
      # @rbs selector: String -- Selector to query
      # @rbs return: Array[ElementHandle] -- All matching elements
      def query_selector_all(selector)
        main_frame.query_selector_all(selector)
      end

      # Create a locator for a selector or function.
      # @rbs selector: String? -- Selector to locate
      # @rbs function: String? -- JavaScript function for function locator
      # @rbs return: Locator -- Locator instance
      def locator(selector = nil, function: nil)
        assert_not_closed

        if function
          raise ArgumentError, "selector and function cannot both be set" if selector

          FunctionLocator.create(self, function)
        elsif selector
          NodeLocator.create(self, selector)
        else
          raise ArgumentError, "selector or function must be provided"
        end
      end

      # Evaluate a function on the first element matching the selector
      # @rbs selector: String -- Selector to query
      # @rbs page_function: String -- JavaScript function to evaluate
      # @rbs *args: untyped -- Arguments to pass to the function
      # @rbs return: untyped -- Evaluation result
      def eval_on_selector(selector, page_function, *args)
        main_frame.eval_on_selector(selector, page_function, *args)
      end

      # Evaluate a function on all elements matching the selector
      # @rbs selector: String -- Selector to query
      # @rbs page_function: String -- JavaScript function to evaluate
      # @rbs *args: untyped -- Arguments to pass to the function
      # @rbs return: untyped -- Evaluation result
      def eval_on_selector_all(selector, page_function, *args)
        main_frame.eval_on_selector_all(selector, page_function, *args)
      end

      # Click an element matching the selector
      # @rbs selector: String -- Selector to click
      # @rbs button: String -- Mouse button ('left', 'right', 'middle')
      # @rbs count: Integer -- Number of clicks
      # @rbs delay: Numeric? -- Delay between clicks in ms
      # @rbs offset: Hash[Symbol, Numeric]? -- Click offset from element center
      # @rbs check_coverage: bool -- Check for an obstruction at the click point
      # @rbs return: void
      def click(selector, button: Mouse::LEFT, count: 1, delay: nil, offset: nil, check_coverage: true)
        main_frame.click(selector, button: button, count: count, delay: delay, offset: offset, check_coverage: check_coverage)
      end

      # Type text into an element matching the selector
      # @rbs selector: String -- Selector to type into
      # @rbs text: String -- Text to type
      # @rbs delay: Numeric -- Delay between key presses in ms
      # @rbs return: void
      def type(selector, text, delay: 0)
        main_frame.type(selector, text, delay: delay)
      end

      # Hover over an element matching the selector
      # @rbs selector: String -- Selector to hover
      # @rbs return: void
      def hover(selector)
        main_frame.hover(selector)
      end

      # Select options on a <select> element matching the selector
      # Triggers 'change' and 'input' events once all options are selected.
      # @rbs selector: String -- Selector for <select> element
      # @rbs *values: String -- Option values to select
      # @rbs return: Array[String] -- Actually selected option values
      def select(selector, *values)
        main_frame.select(selector, *values)
      end

      # Focus an element matching the selector
      # @rbs selector: String -- Selector to focus
      # @rbs return: void
      def focus(selector)
        handle = main_frame.query_selector(selector)
        raise SelectorNotFoundError, selector unless handle

        begin
          handle.focus
        ensure
          handle.dispose
        end
      end

      # Get the page title
      # @rbs return: String -- Page title
      def title
        evaluate('document.title')
      end

      # Get the page URL
      # @rbs return: String -- Page URL
      def url
        @browsing_context.url
      end

      # Get the full HTML contents of the page, including the DOCTYPE.
      # @rbs return: String -- Full HTML contents
      def content
        assert_not_closed

        # Port of Puppeteer's Frame.content().
        # https://github.com/puppeteer/puppeteer/blob/main/packages/puppeteer-core/src/api/Frame.ts
        main_frame.evaluate(<<~JS)
          () => {
            let content = '';
            for (const node of document.childNodes) {
              switch (node) {
                case document.documentElement:
                  content += document.documentElement.outerHTML;
                  break;
                default:
                  content += new XMLSerializer().serializeToString(node);
                  break;
              }
            }
            return content;
          }
        JS
      end

      # Close the page
      # @rbs return: void
      def close
        browser_context.browser.screenshot_lock.synchronize do
          @browsing_context.close.wait unless closed?
        end
      end

      # Check if page is closed
      # @rbs return: bool -- Whether page is closed
      def closed?
        @browsing_context.closed?
      end

      # Get the main frame
      # @rbs return: Frame -- Main frame
      def main_frame
        @main_frame ||= Frame.from(self, @browsing_context)
      end

      # Get the target associated with this page.
      # @rbs return: PageTarget -- Page target
      def target
        @target ||= PageTarget.new(self, @logger)
      end

      # Reloads the page.
      # @rbs timeout: Numeric? -- Navigation timeout in ms (0 for infinite)
      # @rbs wait_until: String | Array[String] -- When to consider navigation complete
      # @rbs ignore_cache: bool -- Whether to ignore the browser cache
      # @rbs return: HTTPResponse? -- Response or nil
      # @rbs signal: AbortSignal? -- Cancel this operation
      def reload(timeout: nil, wait_until: 'load', ignore_cache: false, signal: nil)
        return signal.run { reload(timeout: timeout, wait_until: wait_until, ignore_cache: ignore_cache) } if signal

        assert_not_closed

        reload_options = {}
        reload_options[:ignoreCache] = true if ignore_cache

        main_frame.wait_for_navigation(timeout: timeout, wait_until: wait_until, ignore_same_document: true) do
          @browsing_context.reload(**reload_options).wait
        end
      end

      # Enable or disable request interception.
      # @rbs enable: bool -- Whether to enable interception
      # @rbs return: void
      def set_request_interception(enable)
        assert_not_closed

        @request_interception = toggle_interception(
          ["beforeRequestSent"],
          @request_interception,
          enable,
        )
      end

      # Set extra HTTP headers for the page.
      # @rbs headers: Hash[String, String] -- Extra headers
      # @rbs return: void
      def set_extra_http_headers(headers)
        assert_not_closed

        normalized = HTTPUtils.header_fields(headers, combine: true)
        @browsing_context.set_extra_http_headers(normalized).wait
      end

      # Authenticate to HTTP Basic auth challenges.
      # @rbs credentials: Hash[Symbol, String]? -- Credentials (username/password) or nil to disable
      # @rbs return: void
      def authenticate(credentials)
        assert_not_closed

        @auth_interception = toggle_interception(
          ["authRequired"],
          @auth_interception,
          !credentials.nil?,
        )

        @credentials = credentials
      end

      # Enable or disable cache.
      # @rbs enabled: bool -- Whether to enable cache
      # @rbs return: void
      def set_cache_enabled(enabled = true)
        assert_not_closed

        @browsing_context.set_cache_behavior(enabled ? "default" : "bypass").wait
      end

      # Get the focused frame
      # @rbs return: Frame -- Focused frame
      def focused_frame
        assert_not_closed

        # Evaluate in main frame to find the focused window
        handle = main_frame.evaluate_handle(<<~JS)
          () => {
            let win = window;
            while (
              win.document.activeElement instanceof win.HTMLIFrameElement ||
              win.document.activeElement instanceof win.HTMLFrameElement
            ) {
              if (win.document.activeElement.contentWindow === null) {
                break;
              }
              win = win.document.activeElement.contentWindow;
            }
            return win;
          }
        JS

        # Get the remote value (should be a window object)
        remote_value = handle.remote_value
        handle.dispose

        unless remote_value['type'] == 'window'
          raise "Expected window type, got #{remote_value['type']}"
        end

        # Find the frame with matching context ID
        context_id = remote_value['value']['context']
        frame = frames.find { |f| f.browsing_context.id == context_id }

        raise "Could not find frame with context #{context_id}" unless frame

        frame
      end

      # Get all frames (main frame + all nested child frames)
      # Following Puppeteer's pattern of returning all frames recursively
      # @rbs return: Array[Frame] -- All frames
      def frames
        collect_frames(main_frame)
      end

      # @rbs url_or_predicate: String | ^(Frame) -> untyped
      # @rbs timeout: Numeric?
      # @rbs signal: AbortSignal?
      # @rbs &block: ?() -> untyped
      # @rbs return: Frame
      def wait_for_frame(url_or_predicate, timeout: nil, signal: nil, &block)
        return signal.run { wait_for_frame(url_or_predicate, timeout: timeout, &block) } if signal

        assert_not_closed
        timeout_ms = timeout || @timeout_settings.timeout
        predicate = url_or_predicate.is_a?(String) ? ->(frame) { frame.url == url_or_predicate } : url_or_predicate
        result = Async::Promise.new
        checks = Async::Barrier.new
        listener = proc do |frame|
          next if result.resolved?

          checks.async do
            match = AsyncUtils.await(predicate.call(frame))
            result.resolve(frame) if match && !result.resolved?
          rescue StandardError => error
            result.reject(error) unless result.resolved?
          end
        end
        closed = proc { result.reject(PageClosedError.new) unless result.resolved? }

        begin
          on(:frameattached, &listener)
          on(:framenavigated, &listener)
          @browsing_context.once(:closed, &closed)
          AsyncUtils.async_timeout(timeout_ms, -> do
            frames.each(&listener)
            block&.call
            result.wait
          end).wait
        rescue Async::TimeoutError
          raise TimeoutError, "Timed out after waiting #{timeout_ms}ms"
        ensure
          off(:frameattached, &listener)
          off(:framenavigated, &listener)
          @browsing_context.off(:closed, &closed)
          checks.stop
        end
      end

      # @rbs timeout: Numeric?
      # @rbs signal: AbortSignal?
      # @rbs return: DeviceRequestPrompt
      def wait_for_device_prompt(timeout: nil, signal: nil)
        main_frame.wait_for_device_prompt(timeout: timeout, signal: signal)
      end

      # Get the mouse instance
      # @rbs return: Mouse -- Mouse instance
      def mouse
        @mouse ||= Mouse.new(@browsing_context)
      end

      # Get the keyboard instance
      # @rbs return: Keyboard -- Keyboard instance
      def keyboard
        @keyboard ||= Keyboard.new(self, @browsing_context)
      end

      # Wait for a function to return a truthy value
      # @rbs page_function: String -- JavaScript function to evaluate
      # @rbs options: Hash[Symbol, untyped] -- Wait options (timeout, polling)
      # @rbs *args: untyped -- Arguments to pass to the function
      # @rbs &block: ((JSHandle) -> void)? -- Optional block called with result
      # @rbs return: JSHandle -- Handle to the truthy result
      def wait_for_function(page_function, options = {}, *args, &block)
        main_frame.wait_for_function(page_function, options, *args, &block)
      end

      # Wait for an element matching the selector to appear in the page
      # @rbs selector: String -- Selector to wait for
      # @rbs visible: bool? -- Wait for element to be visible
      # @rbs hidden: bool? -- Wait for element to be hidden
      # @rbs timeout: Numeric? -- Wait timeout in ms
      # @rbs &block: ((ElementHandle?) -> void)? -- Optional block called with element
      # @rbs return: ElementHandle? -- Element or nil if hidden
      # @rbs signal: AbortSignal? -- Cancel this operation
      def wait_for_selector(selector, visible: nil, hidden: nil, timeout: nil, signal: nil, &block)
        main_frame.wait_for_selector(selector, visible: visible, hidden: hidden, timeout: timeout, signal: signal, &block)
      end

      # Set the default timeout for waiting operations (e.g., waitForFunction).
      # @rbs timeout: Numeric -- Timeout in ms
      # @rbs return: void
      def set_default_timeout(timeout)
        raise ArgumentError, 'timeout must be a non-negative number' unless timeout.is_a?(Numeric) && timeout >= 0

        @timeout_settings.set_default_timeout(timeout)
      end

      # Set the default navigation timeout.
      # @rbs timeout: Numeric -- Timeout in ms
      # @rbs return: void
      def set_default_navigation_timeout(timeout)
        raise ArgumentError, 'timeout must be a non-negative number' unless timeout.is_a?(Numeric) && timeout >= 0

        @timeout_settings.set_default_navigation_timeout(timeout)
      end

      # Get the current default timeout in milliseconds.
      # @rbs return: Numeric -- Timeout in ms
      def default_timeout
        @timeout_settings.timeout
      end

      # Get the current default navigation timeout in milliseconds.
      # @rbs return: Numeric -- Navigation timeout in ms
      def default_navigation_timeout
        @timeout_settings.navigation_timeout
      end

      # Get the current default timeout in milliseconds.
      # @rbs return: Numeric -- Timeout in ms
      def get_default_timeout
        default_timeout
      end

      # Get the current default navigation timeout in milliseconds.
      # @rbs return: Numeric -- Navigation timeout in ms
      def get_default_navigation_timeout
        default_navigation_timeout
      end

      # Wait for navigation to complete
      # @rbs timeout: Numeric? -- Navigation timeout in ms (0 for infinite)
      # @rbs wait_until: String -- When to consider navigation complete
      # @rbs &block: (-> void)? -- Optional block to trigger navigation
      # @rbs return: HTTPResponse? -- Response or nil
      # @rbs signal: AbortSignal? -- Cancel this operation
      def wait_for_navigation(timeout: nil, wait_until: 'load', signal: nil, &block)
        main_frame.wait_for_navigation(timeout: timeout, wait_until: wait_until, signal: signal, &block)
      end

      # Wait for a request that matches a URL or predicate.
      # @rbs url_or_predicate: String | ^(HTTPRequest) -> boolish -- URL or predicate
      # @rbs timeout: Numeric? -- Timeout in ms (0 for infinite)
      # @rbs &block: (-> void)? -- Optional block to trigger the request
      # @rbs return: HTTPRequest
      # @rbs signal: AbortSignal? -- Cancel this operation
      def wait_for_request(url_or_predicate, timeout: nil, signal: nil, &block)
        return signal.run { wait_for_request(url_or_predicate, timeout: timeout, &block) } if signal

        assert_not_closed

        timeout_ms = timeout || @timeout_settings.timeout
        predicate = if url_or_predicate.is_a?(Proc)
                      url_or_predicate
                    else
                      ->(request) { request.url == url_or_predicate }
                    end

        promise = Async::Promise.new
        listener = proc do |request|
          next unless predicate.call(request)

          promise.resolve(request) unless promise.resolved?
        end
        close_listener = proc do
          promise.reject(PageClosedError.new) unless promise.resolved?
        end

        begin
          on(:request, &listener)
          @browsing_context.once(:closed, &close_listener)
          Async(&block).wait if block

          if timeout_ms == 0
            promise.wait
          else
            AsyncUtils.async_timeout(timeout_ms, promise).wait
          end
        rescue Async::TimeoutError
          raise TimeoutError, "Timed out after waiting #{timeout_ms}ms"
        ensure
          off(:request, &listener)
          @browsing_context.off(:closed, &close_listener)
        end
      end

      # Wait for a response that matches a URL or predicate.
      # @rbs url_or_predicate: String | ^(HTTPResponse) -> boolish -- URL or predicate
      # @rbs timeout: Numeric? -- Timeout in ms (0 for infinite)
      # @rbs &block: (-> void)? -- Optional block to trigger the response
      # @rbs return: HTTPResponse
      # @rbs signal: AbortSignal? -- Cancel this operation
      def wait_for_response(url_or_predicate, timeout: nil, signal: nil, &block)
        return signal.run { wait_for_response(url_or_predicate, timeout: timeout, &block) } if signal

        assert_not_closed

        timeout_ms = timeout || @timeout_settings.timeout
        predicate = if url_or_predicate.is_a?(Proc)
                      url_or_predicate
                    else
                      ->(response) { response.url == url_or_predicate }
                    end

        promise = Async::Promise.new
        listener = proc do |response|
          next unless predicate.call(response)

          promise.resolve(response) unless promise.resolved?
        end
        close_listener = proc do
          promise.reject(PageClosedError.new) unless promise.resolved?
        end

        begin
          on(:response, &listener)
          @browsing_context.once(:closed, &close_listener)
          Async(&block).wait if block

          if timeout_ms == 0
            promise.wait
          else
            AsyncUtils.async_timeout(timeout_ms, promise).wait
          end
        rescue Async::TimeoutError
          raise TimeoutError, "Timed out after waiting #{timeout_ms}ms"
        ensure
          off(:response, &listener)
          @browsing_context.off(:closed, &close_listener)
        end
      end

      # Retrieve cookies for the current page.
      # @rbs *urls: Array[String] -- URLs to filter cookies by
      # @rbs return: Array[Hash[String, untyped]]
      def cookies(*urls)
        assert_not_closed

        normalized_urls = (urls.empty? ? [url] : urls).map do |cookie_url|
          parse_cookie_url_strict(cookie_url)
        end

        @browsing_context.get_cookies.wait
                         .map { |cookie| CookieUtils.bidi_to_puppeteer_cookie(cookie) }
                         .select do |cookie|
                           normalized_urls.any? do |normalized_url|
                             CookieUtils.test_url_match_cookie(cookie, normalized_url)
                           end
                         end
      end

      # Set cookies for the current page.
      # @rbs *cookies: Array[Hash[String, untyped]] -- Cookie data
      # @rbs **cookie: untyped -- Single cookie via keyword arguments
      # @rbs return: void
      def set_cookie(*cookies, **cookie)
        assert_not_closed

        cookies = cookies.dup
        cookies << cookie unless cookie.empty?

        page_url = url
        page_url_starts_with_http = page_url&.start_with?("http")

        cookies.each do |raw_cookie|
          normalized_cookie = CookieUtils.normalize_cookie_input(raw_cookie)
          cookie_url = normalized_cookie["url"].to_s
          if cookie_url.empty? && page_url_starts_with_http
            cookie_url = page_url
          end

          if cookie_url == "about:blank"
            raise ArgumentError, "Blank page can not have cookie \"#{normalized_cookie["name"]}\""
          end
          if cookie_url.start_with?("data:")
            raise ArgumentError, "Data URL page can not have cookie \"#{normalized_cookie["name"]}\""
          end

          partition_key = normalized_cookie["partitionKey"]
          if !partition_key.nil? && !partition_key.is_a?(String)
            raise ArgumentError, "BiDi only allows domain partition keys"
          end

          normalized_url = parse_cookie_url(cookie_url)
          domain = normalized_cookie["domain"] || normalized_url&.host
          if domain.nil?
            raise ArgumentError, "At least one of the url and domain needs to be specified"
          end

          bidi_cookie = {
            "domain" => domain,
            "name" => normalized_cookie["name"],
            "value" => { "type" => "string", "value" => normalized_cookie["value"] },
          }
          bidi_cookie["path"] = normalized_cookie["path"] if normalized_cookie.key?("path")
          bidi_cookie["httpOnly"] = normalized_cookie["httpOnly"] if normalized_cookie.key?("httpOnly")
          bidi_cookie["secure"] = normalized_cookie["secure"] if normalized_cookie.key?("secure")
          if normalized_cookie.key?("sameSite") && !normalized_cookie["sameSite"].nil?
            bidi_cookie["sameSite"] = CookieUtils.convert_cookies_same_site_cdp_to_bidi(
              normalized_cookie["sameSite"]
            )
          end
          expiry = CookieUtils.convert_cookies_expiry_cdp_to_bidi(normalized_cookie["expires"])
          bidi_cookie["expiry"] = expiry unless expiry.nil?
          bidi_cookie.merge!(CookieUtils.cdp_specific_cookie_properties_from_puppeteer_to_bidi(
                               normalized_cookie,
                               "sourceScheme",
                               "priority",
                               "url"
                             ))

          if partition_key
            @browser_context.user_context.set_cookie(bidi_cookie, source_origin: partition_key).wait
          else
            @browsing_context.set_cookie(bidi_cookie).wait
          end
        end
      end

      # Delete cookies from the current page.
      # @rbs *cookies: Array[Hash[String, untyped]] -- Cookie filters
      # @rbs **cookie: untyped -- Single cookie filter via keyword arguments
      # @rbs return: void
      def delete_cookie(*cookies, **cookie)
        assert_not_closed

        cookies = cookies.dup
        cookies << cookie unless cookie.empty?

        page_url = url

        tasks = cookies.map do |raw_cookie|
          normalized_cookie = CookieUtils.normalize_cookie_input(raw_cookie)
          cookie_url = normalized_cookie["url"] || page_url
          normalized_url = parse_cookie_url(cookie_url.to_s)
          domain = normalized_cookie["domain"] || normalized_url&.host
          if domain.nil?
            raise ArgumentError, "At least one of the url and domain needs to be specified"
          end

          filter = {
            "domain" => domain,
            "name" => normalized_cookie["name"],
          }
          filter["path"] = normalized_cookie["path"] if normalized_cookie.key?("path")

          -> { @browsing_context.delete_cookie(filter).wait }
        end

        AsyncUtils.await_promise_all(*tasks) unless tasks.empty?
      end

      # Wait for a file chooser to be opened
      # @rbs timeout: Numeric? -- Wait timeout in ms (0 for infinite)
      # @rbs &block: (-> void)? -- Optional block to trigger file chooser
      # @rbs return: FileChooser -- File chooser instance
      # @rbs signal: AbortSignal? -- Cancel this operation
      def wait_for_file_chooser(timeout: nil, signal: nil, &block)
        return signal.run { wait_for_file_chooser(timeout: timeout, &block) } if signal

        assert_not_closed

        # Use provided timeout, or default timeout, treating 0 as infinite
        effective_timeout = timeout || @timeout_settings.timeout

        promise = Async::Promise.new
        @file_chooser_waiters << promise

        # Listener for file dialog opened event
        file_dialog_listener = lambda do |info|
          # info contains: element, multiple
          element_info = info['element']
          return unless element_info

          # Create ElementHandle from the element info
          # The element info should have sharedId and/or handle
          element_remote_value = {
            'type' => 'node',
            'sharedId' => element_info['sharedId'],
            'handle' => element_info['handle']
          }.compact

          element = ElementHandle.from(element_remote_value, @browsing_context.default_realm)
          multiple = info['multiple'] || false

          file_chooser = FileChooser.new(element, multiple)
          @file_chooser_waiters.each do |waiter|
            waiter.resolve(file_chooser) unless waiter.resolved?
          end
          @file_chooser_waiters.clear
        end

        begin
          # Register listener before executing the block
          @browsing_context.once(:filedialogopened, &file_dialog_listener)

          # Execute the block that triggers the file chooser
          Async(&block).wait if block

          # Wait for file chooser with timeout
          if effective_timeout == 0
            promise.wait
          else
            AsyncUtils.async_timeout(effective_timeout, promise).wait
          end
        rescue Async::TimeoutError
          @file_chooser_waiters.delete(promise)
          raise TimeoutError, "Waiting for `FileChooser` failed: #{effective_timeout}ms exceeded"
        ensure
          @browsing_context.off(:filedialogopened, &file_dialog_listener)
          @file_chooser_waiters.delete(promise)
        end
      end

      # Wait for network to be idle (no more than concurrency connections for idle_time)
      # Based on Puppeteer's waitForNetworkIdle implementation
      # @rbs idle_time: Numeric -- Time to wait for idle in ms
      # @rbs timeout: Numeric? -- Wait timeout in ms (0 for infinite)
      # @rbs concurrency: Integer -- Max allowed inflight requests
      # @rbs return: void
      # @rbs signal: AbortSignal? -- Cancel this operation
      # @rbs &block: ?() -> untyped
      def wait_for_network_idle(idle_time: 500, timeout: nil, concurrency: 0, signal: nil, &block)
        if signal
          return signal.run do
            wait_for_network_idle(idle_time: idle_time, timeout: timeout, concurrency: concurrency, &block)
          end
        end

        assert_not_closed

        timeout_ms = timeout || @timeout_settings.timeout
        promise = Async::Promise.new
        idle_timer = nil
        idle_timer_mutex = Thread::Mutex.new

        # Only a threshold crossing resets the idle period.
        was_busy = nil
        inflight_listener = lambda do |inflight|
          idle_timer_mutex.synchronize do
            busy = inflight > concurrency
            next if was_busy == busy

            was_busy = busy
            idle_timer&.stop
            idle_timer = nil
            next if busy

            idle_timer = Async do |task|
              task.sleep(idle_time / 1000.0)
              promise.resolve(nil) unless promise.resolved?
            end
          end
        end

        # Close listener
        close_listener = lambda do |_data|
          promise.reject(PageClosedError.new)
        end

        begin
          # Register listeners
          @emitter.on(:inflight_changed, &inflight_listener)
          @browsing_context.on(:closed, &close_listener)
          inflight_listener.call(@inflight_requests)

          AsyncUtils.async_timeout(timeout_ms, -> do
            block&.call
            promise.wait
          end).wait
        rescue Async::TimeoutError
          raise TimeoutError, "Timed out after waiting #{timeout_ms}ms"
        ensure
          # Clean up
          idle_timer_mutex.synchronize do
            idle_timer&.stop
          end
          @emitter.off(:inflight_changed, &inflight_listener)
          @browsing_context.off(:closed, &close_listener)
        end

        nil
      end

      # Emulate a device, combining user agent and viewport emulation.
      # Accepts a `KnownDevices` entry (symbol keys) or an upstream-shaped
      # device hash with string keys.
      # @rbs device: Hash[Symbol | String, untyped] -- Device descriptor
      # @rbs return: void
      def emulate(device)
        viewport = device[:viewport] || device["viewport"] || {}
        user_agent = device[:user_agent] || device["userAgent"] || device["user_agent"]

        set_user_agent(user_agent)
        set_viewport(
          width: viewport[:width] || viewport["width"],
          height: viewport[:height] || viewport["height"],
          device_scale_factor: viewport[:device_scale_factor].nil? ?
            viewport["deviceScaleFactor"] : viewport[:device_scale_factor],
          has_touch: viewport[:has_touch].nil? ? viewport["hasTouch"] : viewport[:has_touch],
          is_mobile: viewport[:is_mobile].nil? ? viewport["isMobile"] : viewport[:is_mobile],
          is_landscape: viewport[:is_landscape].nil? ? viewport["isLandscape"] : viewport[:is_landscape],
        )
      end

      # Set viewport size
      # @rbs width: Integer -- Viewport width in pixels
      # @rbs height: Integer -- Viewport height in pixels
      # @rbs device_scale_factor: Numeric? -- Device pixel ratio override
      # @rbs has_touch: bool? -- Whether touch support is enabled
      # @rbs is_mobile: bool? -- Whether mobile emulation is enabled
      # @rbs is_landscape: bool? -- Whether landscape orientation is requested
      # @rbs return: void
      def set_viewport(width:, height:, device_scale_factor: nil, has_touch: nil, is_mobile: nil, is_landscape: nil)
        previous_has_touch = @viewport ? !!@viewport[:has_touch] : false
        current_has_touch = !!has_touch
        needs_reload = previous_has_touch != current_has_touch

        @viewport = { width: width, height: height }
        @viewport[:device_scale_factor] = device_scale_factor unless device_scale_factor.nil?
        @viewport[:has_touch] = has_touch unless has_touch.nil?
        @viewport[:is_mobile] = is_mobile unless is_mobile.nil?
        @viewport[:is_landscape] = is_landscape unless is_landscape.nil?

        @browsing_context.set_viewport(
          viewport: {
            width: width,
            height: height
          },
          devicePixelRatio: device_scale_factor
        ).wait

        if needs_reload
          max_touch_points = current_has_touch ? 1 : nil
          begin
            @browsing_context.set_touch_override(max_touch_points).wait
          rescue Connection::ProtocolError => error
            unsupported_error = error.message.include?('unknown command') ||
                                error.message.include?('unsupported operation') ||
                                error.message.include?('emulation.setTouchOverride')
            raise unless unsupported_error
          end
          reload
        end
      end

      # Emulate locale
      # @rbs locale: String? -- Locale, or nil to restore the default
      # @rbs return: void
      def emulate_locale(locale = nil)
        assert_not_closed

        @browsing_context.set_locale_override(locale).wait
      end

      # Set geolocation override
      # @rbs longitude: Numeric -- Longitude between -180 and 180
      # @rbs latitude: Numeric -- Latitude between -90 and 90
      # @rbs accuracy: Numeric? -- Non-negative accuracy value
      # @rbs return: void
      def set_geolocation(override = :coordinates, longitude: nil, latitude: nil, accuracy: nil)
        assert_not_closed

        if override.nil?
          return @browsing_context.set_geolocation_override(coordinates: nil).wait
        end
        unless override == :coordinates && longitude && latitude
          raise ArgumentError, "Provide longitude and latitude, or nil to clear the override"
        end

        if longitude < -180 || longitude > 180
          raise ArgumentError, "Invalid longitude \"#{longitude}\": precondition -180 <= LONGITUDE <= 180 failed."
        end
        if latitude < -90 || latitude > 90
          raise ArgumentError, "Invalid latitude \"#{latitude}\": precondition -90 <= LATITUDE <= 90 failed."
        end
        accuracy_value = accuracy.nil? ? 0 : accuracy
        if accuracy_value < 0
          raise ArgumentError, "Invalid accuracy \"#{accuracy_value}\": precondition 0 <= ACCURACY failed."
        end

        coordinates = {
          latitude: latitude,
          longitude: longitude
        }
        coordinates[:accuracy] = accuracy_value

        @browsing_context.set_geolocation_override(
          coordinates: coordinates
        ).wait
      end

      # Set user agent
      # @rbs user_agent: String? -- User agent string or nil to restore original
      # @rbs user_agent_metadata: Hash[Symbol | String, untyped]? -- Optional client hints metadata
      # @rbs return: void
      def set_user_agent(user_agent, user_agent_metadata = nil)
        assert_not_closed

        parsed_user_agent = nil
        client_hints = nil
        platform = nil

        if user_agent.is_a?(Hash)
          options = user_agent.transform_keys(&:to_sym)
          parsed_user_agent = options.key?(:userAgent) ? options[:userAgent] : options[:user_agent]
          client_hints = options[:userAgentMetadata] || options[:user_agent_metadata]
          platform = options[:platform]
          platform = nil if platform == ''
        else
          parsed_user_agent = user_agent
          client_hints = user_agent_metadata
        end

        parsed_user_agent = nil if parsed_user_agent == ""
        @browsing_context.set_user_agent(parsed_user_agent).wait

        if platform && platform != ''
          client_hints = normalize_client_hints_metadata(client_hints)
          client_hints['platform'] = platform
        end

        @browsing_context.set_client_hints_override(
          client_hints ? normalize_client_hints_metadata(client_hints) : nil
        ).wait
      end

      # Get the client window ID for this page.
      # @rbs return: String -- Window ID
      def window_id
        @browsing_context.window_id
      end

      # Get current viewport size
      # @rbs return: Hash[Symbol, Integer]? -- Viewport dimensions
      def viewport
        @viewport&.dup
      end

      alias viewport= set_viewport
      alias default_timeout= set_default_timeout
      alias default_navigation_timeout= set_default_navigation_timeout

      # Set JavaScript enabled state
      # @rbs enabled: bool -- Whether JavaScript is enabled
      # @rbs return: void
      def set_javascript_enabled(enabled)
        assert_not_closed
        @browsing_context.set_javascript_enabled(enabled).wait
      end

      # Evaluate a function before any script runs on every page load.
      # @rbs page_function: String -- JavaScript function or expression
      # @rbs *args: untyped -- Arguments to pass to the function
      # @rbs return: NewDocumentScriptEvaluation -- Script evaluation result with identifier
      def evaluate_on_new_document(page_function, *args)
        assert_not_closed

        # Build the evaluation expression as an IIFE
        expression = build_evaluation_expression(page_function, *args)

        # Add as preload script
        script_id = @browsing_context.add_preload_script(expression).wait

        NewDocumentScriptEvaluation.new(script_id)
      end

      # Remove a script injected by evaluateOnNewDocument.
      # @rbs identifier: String -- Script identifier from NewDocumentScriptEvaluation
      # @rbs return: void
      def remove_script_to_evaluate_on_new_document(identifier)
        assert_not_closed
        @browsing_context.remove_preload_script(identifier).wait
      end

      # Expose a Ruby callable as a function in the page's global context.
      # The function persists across navigations.
      # @rbs name: String -- Function name to expose on globalThis
      # @rbs pptr_function: untyped -- Callable or module-like object with default export
      # @rbs &block: (*untyped) -> untyped -- Ruby block to execute when function is called
      # @rbs return: void
      def expose_function(name, pptr_function = nil, &block)
        assert_not_closed

        handler = block
        if handler.nil?
          if pptr_function.respond_to?(:call)
            handler = pptr_function
          elsif pptr_function.is_a?(Hash)
            handler = pptr_function[:default] || pptr_function["default"]
          end
        end
        unless handler&.respond_to?(:call)
          raise ArgumentError, "expose_function requires a callable"
        end

        main_frame.expose_function(name, handler)
      end

      # Remove an exposed function.
      # @rbs name: String -- Function name to remove
      # @rbs return: void
      def remove_exposed_function(name)
        assert_not_closed
        main_frame.remove_exposed_function(name)
      end

      # Check if JavaScript is enabled
      # @rbs return: bool -- Whether JavaScript is enabled
      def javascript_enabled?
        @browsing_context.javascript_enabled?
      end

      # Navigate backward in history
      # @rbs wait_until: String -- When to consider navigation complete
      # @rbs timeout: Numeric? -- Navigation timeout in ms (0 for infinite)
      # @rbs return: HTTPResponse? -- Response or nil
      # @rbs signal: AbortSignal? -- Cancel this operation
      def go_back(wait_until: 'load', timeout: nil, signal: nil)
        return signal.run { go_back(wait_until: wait_until, timeout: timeout) } if signal

        go(-1, wait_until: wait_until, timeout: timeout)
      end

      # Navigate forward in history
      # @rbs wait_until: String -- When to consider navigation complete
      # @rbs timeout: Numeric? -- Navigation timeout in ms (0 for infinite)
      # @rbs return: HTTPResponse? -- Response or nil
      # @rbs signal: AbortSignal? -- Cancel this operation
      def go_forward(wait_until: 'load', timeout: nil, signal: nil)
        return signal.run { go_forward(wait_until: wait_until, timeout: timeout) } if signal

        go(1, wait_until: wait_until, timeout: timeout)
      end

      private

      # Count all frames together. A response, failure or finish settles every
      # outstanding request for that id, including retries during authentication.
      def track_network_event(event, data)
        case event
        when :request
          @pending_requests[data.id] += 1
          @inflight_requests += 1
        when :response, :requestfailed, :requestfinished
          request = event == :response ? data.request : data
          count = @pending_requests.delete(request.id)
          return unless count

          @inflight_requests -= count
        when :close
          @pending_requests.clear
          @inflight_requests = 0
          return
        else
          return
        end
        @emitter.emit(:inflight_changed, @inflight_requests)
      end

      # Open the recording output file, honoring the overwrite flag and the
      # global symlink policy. With overwrite false, an existing file raises
      # Errno::EEXIST; symlinked paths raise Errno::ELOOP when following is
      # disabled.
      # @rbs path: String -- Destination file path
      # @rbs overwrite: bool? -- Overwrite an existing file
      # @rbs return: File -- Open binary write handle
      def open_record_stream(path, overwrite)
        no_follow = !Bidi.follow_symlinks? && File.const_defined?(:NOFOLLOW)
        flags = File::WRONLY | File::CREAT
        flags |= overwrite == false ? File::EXCL : File::TRUNC
        flags |= File::NOFOLLOW if no_follow

        # No-follow files are created with mode 0600, mirroring upstream.
        if no_follow
          File.open(path, flags, 0o600, binmode: true)
        else
          File.open(path, flags, binmode: true)
        end
      end

      def request_listener_for(listener)
        @request_handlers[listener] ||= lambda do |request|
          request.enqueue_intercept_action do
            listener.call(request)
          end
        end
      end

      # Navigate history by delta.
      #
      # In Firefox, BFCache restores may emit `browsingContext.navigationStarted`
      # without firing `domContentLoaded` / `load`. We treat such navigations as
      # completed if we don't observe a navigation request shortly after start.
      # @rbs delta: Integer -- Steps to go back (negative) or forward (positive)
      # @rbs wait_until: String -- When to consider navigation complete
      # @rbs timeout: Numeric? -- Navigation timeout in ms (0 for infinite)
      # @rbs return: HTTPResponse? -- Response or nil
      def go(delta, wait_until:, timeout:)
        assert_not_closed

        timeout_ms = timeout || @timeout_settings.navigation_timeout
        load_event = wait_until == 'domcontentloaded' ? :dom_content_loaded : :load

        started_promise = Async::Promise.new
        load_promise = Async::Promise.new
        navigation_request_promise = Async::Promise.new

        navigation_id = nil
        navigation_url = nil

        session = @browsing_context.user_context.browser.session

        history_listener = proc do
          started_promise.resolve(:history_updated) unless started_promise.resolved?
        end

        fragment_listener = proc do
          started_promise.resolve(:fragment_navigated) unless started_promise.resolved?
        end

        nav_started_listener = proc do |info|
          next unless info['context'] == @browsing_context.id

          navigation_id = info['navigation']
          navigation_url = info['url']
          started_promise.resolve(:navigation_started) unless started_promise.resolved?
        end

        request_listener = proc do |request|
          next unless navigation_id
          next unless request&.navigation == navigation_id

          navigation_request_promise.resolve(nil) unless navigation_request_promise.resolved?
        end

        load_listener = proc do
          load_promise.resolve(nil) unless load_promise.resolved?
        end

        closed_listener = proc do
          started_promise.reject(PageClosedError.new) unless started_promise.resolved?
        end

        begin
          session.on('browsingContext.navigationStarted', &nav_started_listener)
          @browsing_context.on(:history_updated, &history_listener)
          @browsing_context.on(:fragment_navigated, &fragment_listener)
          @browsing_context.on(:request, &request_listener)
          @browsing_context.once(load_event, &load_listener)
          @browsing_context.once(:closed, &closed_listener)

          @browsing_context.traverse_history(delta).wait
        rescue Connection::ProtocolError => e
          # "History entry with delta X not found" - at history edge
          return nil if e.message.include?('not found')
          raise
        end

        begin
          # If nothing starts soon, assume we're at the history edge.
          start_timeout_ms = timeout_ms.positive? ? [timeout_ms.to_i, 500].min : 500
          start_type = AsyncUtils.async_timeout(start_timeout_ms, started_promise).wait
        rescue Async::TimeoutError
          return nil
        end

        case start_type
        when :history_updated, :fragment_navigated
          nil
        when :navigation_started
          # Determine BFCache restore (no navigation request) vs full navigation.
          begin
            AsyncUtils.async_timeout(200, navigation_request_promise).wait

            begin
              if timeout_ms == 0
                load_promise.wait
              else
                AsyncUtils.async_timeout(timeout_ms, load_promise).wait
              end
            rescue Async::TimeoutError
              raise Puppeteer::Bidi::TimeoutError, "Navigation timeout of #{timeout_ms} ms exceeded"
            end

            HTTPResponse.for_bfcache(url: @browsing_context.url)
          rescue Async::TimeoutError
            # No navigation request observed: treat as BFCache restore.
            @browsing_context.instance_variable_set(:@url, navigation_url) if navigation_url
            @browsing_context.navigation&.dispose unless @browsing_context.navigation&.disposed?

            HTTPResponse.for_bfcache(url: navigation_url || @browsing_context.url)
          end
        else
          nil
        end
      ensure
        session.off('browsingContext.navigationStarted', &nav_started_listener)
        @browsing_context.off(:history_updated, &history_listener)
        @browsing_context.off(:fragment_navigated, &fragment_listener)
        @browsing_context.off(:request, &request_listener)
        @browsing_context.off(load_event, &load_listener)
        @browsing_context.off(:closed, &closed_listener)
      end

      # Recursively collect all frames starting from the given frame
      # @rbs frame: Frame -- Starting frame
      # @rbs return: Array[Frame] -- All frames in subtree
      def collect_frames(frame)
        result = [frame]
        frame.child_frames.each do |child|
          result.concat(collect_frames(child))
        end
        result
      end

      # Check if this page is closed and raise error if so
      # @rbs return: void
      def assert_not_closed
        raise PageClosedError if closed?
      end

      # @rbs cookie_url: String -- Cookie URL
      # @rbs return: URI::Generic? -- Parsed URL or nil
      def parse_cookie_url(cookie_url)
        return nil if cookie_url.nil? || cookie_url.empty?

        URI.parse(cookie_url)
      rescue URI::InvalidURIError
        nil
      end

      def parse_cookie_url_strict(cookie_url)
        normalized_url = URI.parse(cookie_url.to_s)
        if normalized_url.scheme.nil? ||
           (normalized_url.scheme.match?(/\Ahttps?\z/i) && normalized_url.host.to_s.empty?)
          raise ArgumentError, "Invalid URL"
        end
        normalized_url
      rescue URI::InvalidURIError
        raise ArgumentError, "Invalid URL"
      end

      def toggle_interception(phases, interception, expected)
        if expected && interception.nil?
          return @browsing_context.add_intercept(phases: phases).wait
        end
        if !expected && interception
          @browsing_context.user_context.browser.remove_intercept(interception).wait
          return nil
        end
        interception
      end

      # @rbs clip_x: Numeric -- Clip x coordinate
      # @rbs clip_y: Numeric -- Clip y coordinate
      # @rbs clip_width: Numeric -- Clip width
      # @rbs clip_height: Numeric -- Clip height
      # @rbs return: Array[Integer] -- Processed clip [x, y, width, height]
      # ref: https://github.com/puppeteer/puppeteer/commit/2275c3c0c801d42514d6de127b9b1537d20356a9
      def process_clip(clip_x:, clip_y:, clip_width:, clip_height:)
        rounded_x = clip_x.round
        rounded_y = clip_y.round
        [
          rounded_x,
          rounded_y,
          (clip_width + (clip_x - rounded_x)).round,
          (clip_height + (clip_y - rounded_y)).round,
        ]
      end

      # Build an evaluation expression from a function and arguments.
      # Following Puppeteer's evaluationExpression pattern.
      # @rbs page_function: String -- JavaScript function or expression
      # @rbs *args: untyped -- Arguments to pass to the function
      # @rbs return: String -- IIFE expression
      def build_evaluation_expression(page_function, *args)
        page_function_str = page_function.strip

        is_function = page_function_str.match?(/\A\s*(?:async\s+)?(?:\(.*?\)|[a-zA-Z_$][\w$]*)\s*=>/) ||
                      page_function_str.match?(/\A\s*(?:async\s+)?function\s*\w*\s*\(/)

        if !args.empty? && !is_function
          raise ArgumentError, "Cannot evaluate a string with arguments"
        end

        args_str = args.map { |arg| serialize_arg_for_preload(arg) }.join(", ")

        if is_function
          "() => { (#{page_function_str})(#{args_str}); }"
        else
          "() => { #{page_function_str} }"
        end
      end

      # Serialize an argument for use in preload script.
      # Unlike BiDi serialization, this produces JavaScript literal strings.
      # @rbs arg: untyped -- Argument to serialize
      # @rbs return: String -- JavaScript literal
      def serialize_arg_for_preload(arg)
        case arg
        when String
          JSON.generate(arg)
        when Integer
          arg.abs > (2**53 - 1) ? "#{arg}n" : arg.to_s
        when Float
          arg.to_s
        when TrueClass, FalseClass
          arg.to_s
        when NilClass
          "null"
        when Array, Hash
          JSON.generate(arg)
        else
          JSON.generate(arg.to_s)
        end
      end

      # Normalize user agent metadata/client hints keys to camelCase.
      # @rbs client_hints: Hash[Symbol | String, untyped]? -- Raw metadata hash
      # @rbs return: Hash[String, untyped] -- Normalized metadata
      def normalize_client_hints_metadata(client_hints)
        hints = client_hints || {}
        hints.each_with_object({}) do |(key, value), result|
          key_string = key.to_s
          normalized_key = if key_string.include?('_')
                             parts = key_string.split('_')
                             parts[0] + parts[1..].map(&:capitalize).join
                           else
                             key_string
                           end
          result[normalized_key] = value
        end
      end

      def parse_pdf_options(options, length_unit)
        defaults = {
          scale: 1,
          display_header_footer: false,
          header_template: "",
          footer_template: "",
          print_background: false,
          landscape: false,
          page_ranges: "",
          prefer_css_page_size: false,
          omit_background: false,
          outline: false,
          tagged: true,
          wait_for_fonts: true
        }

        width, height = PAPER_FORMATS.fetch("letter").fetch(length_unit).values_at(:width, :height)
        format = options[:format]
        if format
          format_key = format.to_s.downcase
          format_dimensions = PAPER_FORMATS[format_key]
          raise "Unknown paper format: #{format}" unless format_dimensions

          dimensions = format_dimensions[length_unit]
          width = dimensions[:width]
          height = dimensions[:height]
        else
          width = convert_print_parameter_to_length_unit(options[:width], length_unit) || width
          height = convert_print_parameter_to_length_unit(options[:height], length_unit) || height
        end

        margin_options = options[:margin]
        if margin_options.is_a?(Hash)
          margin_options = margin_options.transform_keys(&:to_sym)
        else
          margin_options = {}
        end
        margin = {
          top: convert_print_parameter_to_length_unit(margin_options[:top], length_unit) || 0,
          left: convert_print_parameter_to_length_unit(margin_options[:left], length_unit) || 0,
          bottom: convert_print_parameter_to_length_unit(margin_options[:bottom], length_unit) || 0,
          right: convert_print_parameter_to_length_unit(margin_options[:right], length_unit) || 0
        }

        options = options.merge(tagged: true) if options[:outline]

        defaults.merge(options).merge(
          width: width,
          height: height,
          margin: margin
        )
      end

      def convert_print_parameter_to_length_unit(parameter, length_unit)
        return nil if parameter.nil?

        pixels = nil

        if parameter.is_a?(Numeric)
          pixels = parameter
        elsif parameter.is_a?(String)
          text = parameter
          unit = text[-2, 2].to_s.downcase
          if UNIT_TO_PIXELS.key?(unit)
            value_text = text[0...-2]
          else
            unit = "px"
            value_text = text
          end
          value = parse_print_parameter_value(text, value_text)
          pixels = value * UNIT_TO_PIXELS[unit]
        else
          raise "page.pdf() Cannot handle parameter type: #{js_typeof(parameter)}"
        end

        pixels / UNIT_TO_PIXELS.fetch(length_unit)
      end

      def parse_print_parameter_value(text, value_text)
        value = Float(value_text)
        raise "Failed to parse parameter value: #{text}" if value.nan?

        value
      rescue ArgumentError
        raise "Failed to parse parameter value: #{text}"
      end

      def js_typeof(value)
        case value
        when String
          "string"
        when Numeric
          "number"
        when TrueClass, FalseClass
          "boolean"
        when Proc, Method
          "function"
        else
          "object"
        end
      end
    end

    # Result of evaluateOnNewDocument containing the script identifier.
    # Can be used to remove the script later.
    class NewDocumentScriptEvaluation
      attr_reader :identifier #: String

      # @rbs identifier: String -- Script identifier
      # @rbs return: void
      def initialize(identifier)
        @identifier = identifier
      end
    end
  end
end
