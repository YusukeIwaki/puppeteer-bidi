# frozen_string_literal: true
# rbs_inline: enabled

require 'async'
require 'async/promise'

module Puppeteer
  module Bidi
    # Firefox only supplies the identifier when installing an extension.
    class Extension
      attr_reader :id, :path, :name, :version

      def initialize(id, path)
        raise ArgumentError, "Extension ID is required" if id.to_s.empty?

        @id = id
        @path = path
        @name = @version = ""
      end

      def enabled?
        true
      end

      def workers
        raise UnsupportedOperationError
      end

      alias pages workers

      def trigger_action(_page)
        raise UnsupportedOperationError
      end
    end

    # Browser represents a browser instance with BiDi connection
    class Browser
      PAGE_EVENTS = %i[console request response requestfinished requestfailed requestservedfromcache disconnected].freeze
      TARGET_EVENTS = %i[targetcreated targetchanged targetdestroyed].freeze

      attr_reader :screenshot_lock #: Mutex
      attr_reader :connection #: Connection
      attr_reader :process #: untyped
      attr_reader :default_browser_context #: BrowserContext
      attr_reader :ws_endpoint #: String?
      attr_reader :logger #: (^(String) -> (^(untyped) -> void)?)? -- Logger factory for protocol diagnostics
      attr_reader :logger_explicit #: bool -- Whether the logger was explicitly supplied

      # @rbs connection: Connection -- BiDi connection
      # @rbs launcher: BrowserLauncher? -- Browser launcher instance
      # @rbs ws_endpoint: String? -- WebSocket endpoint URL
      # @rbs accept_insecure_certs: bool -- Accept insecure certificates
      # @rbs return: Browser -- Browser instance
      def self.create(connection:, launcher: nil, ws_endpoint: nil, accept_insecure_certs: false, download_behavior: nil)
        # Create a new BiDi session
        session = Core::Session.from(
          connection: connection,
          capabilities: {
            alwaysMatch: {
              acceptInsecureCerts: accept_insecure_certs,
              unhandledPromptBehavior: { default: 'ignore' },
              webSocketUrl: true,
            },
          },
        ).wait

        # Firefox may support only one of the two collector types.
        %w[request response].each do |type|
          session.async_send_command("network.addDataCollector", {
            dataTypes: [type], maxEncodedDataSize: 20_000_000,
          }).wait
        rescue Connection::ProtocolError => error
          connection.logger&.call(Debug::ERROR)&.call(error)
        end

        core_browser = Core::Browser.from(session).wait
        session.browser = core_browser
        if download_behavior
          core_browser.set_download_behavior(download_behavior, Core::UserContext::DEFAULT).wait
        end

        new(
          connection: connection,
          launcher: launcher,
          core_browser: core_browser,
          session: session,
          ws_endpoint: ws_endpoint,
        )
      end

      # @rbs connection: Connection -- BiDi connection
      # @rbs launcher: BrowserLauncher? -- Browser launcher instance
      # @rbs core_browser: Core::Browser -- Core browser instance
      # @rbs session: Core::Session -- BiDi session
      # @rbs ws_endpoint: String? -- WebSocket endpoint URL
      # @rbs return: void
      def initialize(connection:, launcher:, core_browser:, session:, ws_endpoint:)
        @connection = connection
        @logger = connection.logger
        @logger_explicit = connection.logger_explicit
        @launcher = launcher
        @closed = false
        @disconnected = false
        @core_browser = core_browser
        @session = session
        @ws_endpoint = ws_endpoint
        @screenshot_lock = Mutex.new
        @emitter = Core::EventEmitter.new
        @browser_contexts = {}

        @core_browser.once(:disconnected) do
          @disconnected = true
          @emitter.emit(:disconnected)
          @emitter.dispose
        end

        # Create default browser context
        default_user_context = @core_browser.default_user_context
        @default_browser_context = browser_context_for(default_user_context)

        register_exit_cleanup if @launcher
        pending = session.take_pending_console
        unless pending.empty?
          Async do |task|
            task.yield
            pending.each { |entry| session.emit("log.entryAdded", entry) if connected? }
          end
        end
      end

      # Launch a new Firefox browser instance
      # @rbs executable_path: String? -- Path to browser executable
      # @rbs user_data_dir: String? -- Path to user data directory
      # @rbs headless: bool -- Run browser in headless mode
      # @rbs args: Array[String]? -- Additional browser arguments
      # @rbs timeout: Numeric? -- Launch timeout in seconds
      # @rbs accept_insecure_certs: bool -- Accept insecure certificates
      # @rbs logger: (^(String) -> (^(untyped) -> void)?)? -- Logger factory for protocol diagnostics
      # @rbs headers: Hash[String, String]? -- Deprecated handshake headers, superseded by ws_options
      # @rbs ws_options: Hash[Symbol, untyped]? -- WebSocket options (:headers, :keep_alive, :keep_alive_interval_ms)
      # @rbs return: Browser -- Browser instance
      def self.launch(executable_path: nil, user_data_dir: nil, headless: true, args: nil, timeout: nil,
                      accept_insecure_certs: false, logger: nil, headers: nil, ws_options: nil,
                      target_filter: nil, download_behavior: nil, enable_extensions: nil)
        if target_filter
          raise UnsupportedOperationError, "targetFilter is not supported with the WebDriver BiDi protocol"
        end

        launcher = BrowserLauncher.new(
          executable_path: executable_path,
          user_data_dir: user_data_dir,
          headless: headless,
          args: args || [],
          logger: logger
        )

        ws_endpoint = launcher.launch

        # Create transport and connection
        transport = Transport.new(ws_endpoint, logger: logger, headers: headers, ws_options: ws_options)

        # Start transport connection in background thread with Sync reactor
        # Sync is the preferred way to run async code at the top level
        timeout_ms = ((timeout || 30) * 1000).to_i
        AsyncUtils.async_timeout(timeout_ms) { transport.connect }.wait

        connection = Connection.new(transport, logger: logger)

        browser = create(connection: connection, launcher: launcher, ws_endpoint: ws_endpoint,
                         accept_insecure_certs: accept_insecure_certs, download_behavior: download_behavior)
        browser.wait_for_target { |target| target.type == "page" }
        if enable_extensions.is_a?(Array) && !enable_extensions.empty?
          AsyncUtils.await_promise_all(*enable_extensions.map { |path| -> { browser.install_extension(path) } })
        end
        browser
      rescue StandardError
        transport&.close
        launcher&.kill
        raise
      end

      # Connect to an existing Firefox browser instance
      # @rbs ws_endpoint: String -- WebSocket endpoint URL
      # @rbs timeout: Numeric? -- Connect timeout in seconds
      # @rbs accept_insecure_certs: bool -- Accept insecure certificates
      # @rbs logger: (^(String) -> (^(untyped) -> void)?)? -- Logger factory for protocol diagnostics
      # @rbs headers: Hash[String, String]? -- Deprecated handshake headers, superseded by ws_options
      # @rbs ws_options: Hash[Symbol, untyped]? -- WebSocket options (:headers, :keep_alive, :keep_alive_interval_ms)
      # @rbs return: Browser -- Browser instance
      def self.connect(ws_endpoint, timeout: nil, accept_insecure_certs: false, logger: nil,
                       headers: nil, ws_options: nil, target_filter: nil, download_behavior: nil)
        if target_filter
          raise UnsupportedOperationError, "targetFilter is not supported with the WebDriver BiDi protocol"
        end

        transport = Transport.new(ws_endpoint, logger: logger, headers: headers, ws_options: ws_options)
        timeout_ms = ((timeout || 30) * 1000).to_i
        AsyncUtils.async_timeout(timeout_ms) { transport.connect }.wait
        connection = Connection.new(transport, logger: logger)

        # Verify that this endpoint speaks WebDriver BiDi before creating a
        # new session. A successful status response proves protocol support;
        # readiness is not required (an endpoint with a running session
        # reports ready=false).
        begin
          connection.async_send_command('session.status', {}, timeout: timeout_ms).wait
        rescue Connection::ProtocolError => error
          raise Error, "WebDriver BiDi endpoint is not available: #{error.message}"
        end

        create(connection: connection, launcher: nil, ws_endpoint: ws_endpoint,
               accept_insecure_certs: accept_insecure_certs, download_behavior: download_behavior)
      rescue StandardError
        transport&.close
        raise
      end

      # Get BiDi session status
      # @rbs return: untyped -- Session status
      def status
        @connection.async_send_command('session.status').wait
      end

      # Get the browser's original user agent
      # @rbs return: String -- User agent string
      def user_agent
        @session.capabilities["userAgent"]
      end

      # Create a new page (Puppeteer-like API)
      # @rbs background: bool? -- Whether to open the page in background
      # @rbs type: String? -- 'tab' or 'window'
      # @rbs window_bounds: Hash[Symbol | String, untyped]? -- Initial window bounds for window pages
      # @rbs return: Page -- New page instance
      def new_page(background: nil, type: nil, window_bounds: nil)
        @default_browser_context.new_page(background: background, type: type, window_bounds: window_bounds)
      end

      # Create a new browser context
      # @rbs return: BrowserContext -- New browser context
      def create_browser_context(download_behavior: nil)
        options = {}
        options[:download_behavior] = download_behavior if download_behavior
        user_context = @core_browser.create_user_context(**options).wait
        browser_context_for(user_context)
      end

      # @rbs path: String -- Path to the extension
      # @rbs return: Extension
      def install_extension(path)
        Extension.new(@core_browser.install_extension(path).wait, path)
      end

      # @rbs extension: Extension | String -- Installed extension or its identifier
      # @rbs return: void
      def uninstall_extension(extension)
        @core_browser.uninstall_extension(extension.is_a?(Extension) ? extension.id : extension).wait
      end

      # Get all pages
      # @rbs return: Array[Page] -- All pages
      def pages
        return [] if @closed || @disconnected

        @default_browser_context.pages
      end

      # Get all known targets.
      # @rbs return: Array[BrowserTarget | PageTarget | FrameTarget] -- Known targets
      def targets
        each_target.to_a
      end

      # Get the browser target.
      # @rbs return: BrowserTarget -- Browser target
      def target
        @target ||= BrowserTarget.new(self, @logger)
      end

      # Get all cookies in the default browser context.
      # @rbs return: Array[Hash[String, untyped]] -- Cookies
      def cookies
        @default_browser_context.cookies
      end

      # Set cookies in the default browser context.
      # @rbs *cookies: Array[Hash[String, untyped]] -- Cookie data
      # @rbs **cookie: untyped -- Single cookie via keyword arguments
      # @rbs return: void
      def set_cookie(*cookies, **cookie)
        @default_browser_context.set_cookie(*cookies, **cookie)
      end

      # Delete cookies in the default browser context.
      # @rbs *cookies: Array[Hash[String, untyped]] -- Cookies to delete
      # @rbs **cookie: untyped -- Single cookie via keyword arguments
      # @rbs return: void
      def delete_cookie(*cookies, **cookie)
        @default_browser_context.delete_cookie(*cookies, **cookie)
      end

      # Delete cookies matching the provided filters in the default browser context.
      # @rbs *filters: Array[Hash[String, untyped]] -- Cookie filters
      # @rbs **filter: untyped -- Single filter via keyword arguments
      # @rbs return: void
      def delete_matching_cookies(*filters, **filter)
        @default_browser_context.delete_matching_cookies(*filters, **filter)
      end

      # Set permission states in the default browser context.
      # @rbs origin: String | Symbol -- Origin URL (must not be '*')
      # @rbs *permissions: Hash[Symbol | String, untyped] -- Permission descriptors with states
      # @rbs return: void
      def set_permission(origin, *permissions)
        @default_browser_context.set_permission(origin, *permissions)
      end

      # Get browser window bounds for a given window ID.
      # @rbs window_id: String -- Window ID
      # @rbs return: Hash[Symbol, untyped] -- Window bounds hash
      def get_window_bounds(window_id)
        info = @core_browser.get_client_window_info(window_id).wait
        {
          left: info['x'],
          top: info['y'],
          width: info['width'],
          height: info['height'],
          window_state: info['state']
        }
      end

      # Set browser window bounds for a given window ID.
      # @rbs window_id: String -- Window ID
      # @rbs window_bounds: Hash[Symbol | String, untyped] -- Bounds/state to apply
      # @rbs return: void
      def set_window_bounds(window_id, window_bounds)
        normalized = window_bounds.transform_keys(&:to_sym)
        window_state = normalized[:window_state] || normalized[:windowState] || 'normal'
        window_state = window_state.to_s

        params = if window_state == 'normal'
                   {
                     clientWindow: window_id,
                     state: 'normal',
                     x: normalized[:left],
                     y: normalized[:top],
                     width: normalized[:width],
                     height: normalized[:height]
                   }
                 else
                   {
                     clientWindow: window_id,
                     state: window_state
                   }
                 end

        @core_browser.set_client_window_state(params).wait
      end

      # @api private
      def emit_page_event(event, data)
        @emitter.emit(event, data)
      end

      # Register event handler
      # @rbs event: String | Symbol -- Event name
      # @rbs &block: (untyped) -> void -- Event handler
      # @rbs return: Browser -- This browser
      def on(event, &block)
        if TARGET_EVENTS.include?(event.to_sym) || PAGE_EVENTS.include?(event.to_sym)
          @emitter.on(event, &block)
        else
          @connection.on(event, &block)
        end
        self
      end

      # Register a one-time event handler
      # @rbs event: String | Symbol -- Event name
      # @rbs &block: (untyped) -> void -- Event handler
      # @rbs return: Browser -- This browser
      def once(event, &block)
        if TARGET_EVENTS.include?(event.to_sym) || PAGE_EVENTS.include?(event.to_sym)
          @emitter.once(event, &block)
        else
          # @type var wrapper: ^(untyped) -> void
          wrapper = proc do |data|
            @connection.off(event, &wrapper)
            block.call(data)
          end
          @connection.on(event, &wrapper)
        end
        self
      end

      # Remove an event handler
      # @rbs event: String | Symbol -- Event name
      # @rbs &block: ((untyped) -> void)? -- Event handler to remove
      # @rbs return: Browser -- This browser
      def off(event, &block)
        if TARGET_EVENTS.include?(event.to_sym) || PAGE_EVENTS.include?(event.to_sym)
          @emitter.off(event, &block)
        else
          @connection.off(event, &block)
        end
        self
      end

      # Close the browser
      # @rbs return: void
      def close
        return if @closed

        @closed = true

        begin
          begin
            @core_browser.close.wait unless @connection.closed?
          rescue StandardError => e
            debug_error(e)
          ensure
            @connection.close
          end
        rescue => e
          debug_error(e)
        ensure
          @emitter.dispose
        end

        @launcher&.kill
      end

      # Disconnect from the browser (does not close the browser process).
      # @rbs return: void
      def disconnect
        return if @closed || @disconnected

        @disconnected = true

        begin
          @session.end_session
        rescue StandardError => e
          debug_error(e)
        ensure
          begin
            @connection.close
          rescue StandardError => e
            debug_error(e)
          ensure
            @emitter.dispose
          end
        end
      end

      # @rbs return: bool
      def closed?
        @closed
      end

      # @rbs return: bool
      def disconnected?
        @disconnected
      end

      # Whether the browser is still connected, mirroring upstream
      # `Browser.connected`.
      # @rbs return: bool
      def connected?
        !@disconnected
      end

      # Wait until a target (top-level browsing context) satisfies the predicate.
      # @rbs timeout: Integer? -- Timeout in milliseconds (default: 30000)
      # @rbs &predicate: (BrowserTarget | PageTarget | FrameTarget) -> boolish -- Predicate for each Target
      # @rbs return: BrowserTarget | PageTarget | FrameTarget -- Matching target
      # @rbs signal: AbortSignal? -- Cancel this operation
      def wait_for_target(timeout: nil, signal: nil, &predicate)
        return signal.run { wait_for_target(timeout: timeout, &predicate) } if signal

        predicate ||= ->(_target) { true }
        timeout_ms = timeout || 30_000
        raise ArgumentError, 'timeout must be >= 0' if timeout_ms && timeout_ms.negative?

        if (target = find_target(predicate))
          return target
        end

        promise = Async::Promise.new
        session_listeners = []
        browser_listeners = []

        cleanup = lambda do
          session_listeners.each do |event, listener|
            @session.off(event, &listener)
          end
          session_listeners.clear

          browser_listeners.each do |event, listener|
            @core_browser.off(event, &listener)
          end
          browser_listeners.clear
        end

        check_and_resolve = lambda do
          return if promise.resolved?

          begin
            if (match = find_target(predicate))
              promise.resolve(match)
              cleanup.call
            end
          rescue => error
            promise.reject(error) unless promise.resolved?
            cleanup.call
          end
        end

        session_listener = proc { |_data| check_and_resolve.call }
        session_events = [
          :'browsingContext.contextCreated',
          :'browsingContext.navigationStarted',
          :'browsingContext.navigationCommitted',
          :'browsingContext.historyUpdated',
          :'browsingContext.fragmentNavigated',
          :'browsingContext.domContentLoaded',
          :'browsingContext.load'
        ]

        session_events.each do |event|
          @session.on(event, &session_listener)
          session_listeners << [event, session_listener]
        end

        browser_disconnect_listener = proc do |reason|
          next if promise.resolved?

          promise.reject(Core::BrowserDisconnectedError.new(reason || 'Browser disconnected'))
          cleanup.call
        end

        @core_browser.on(:disconnected, &browser_disconnect_listener)
        browser_listeners << [:disconnected, browser_disconnect_listener]

        # Re-check after listeners are set up to avoid missing fast events.
        check_and_resolve.call

        begin
          result = if timeout_ms
                     AsyncUtils.async_timeout(timeout_ms, promise).wait
                   else
                     promise.wait
                   end
        rescue Async::TimeoutError
          raise TimeoutError, "Waiting for target failed: timeout #{timeout_ms}ms exceeded"
        ensure
          cleanup.call
        end

        result
      end

      # Wait for browser process to exit
      # @rbs return: void
      def wait_for_exit
        @launcher&.wait
      end

      private

      # @rbs return: void
      def register_exit_cleanup
        at_exit do
          next if @closed || @disconnected

          begin
            @launcher&.kill
          rescue StandardError => e
            debug_error(e)
          end
        end
      end

      # Report swallowed errors through the error logger when enabled.
      # Without an explicit logger, preserve the legacy env-gated warning.
      def debug_error(error)
        debug_error_fn = @logger&.call(Debug::ERROR)
        if debug_error_fn
          debug_error_fn.call(error)
        elsif !@logger_explicit && ENV['DEBUG_BIDI_COMMAND']
          warn(error.full_message)
        end
      end

      # @rbs () -> Enumerator[BrowserTarget | PageTarget | FrameTarget, void]
      #    | () { (BrowserTarget | PageTarget | FrameTarget) -> void } -> void
      def each_target(&block)
        return enum_for(:each_target) unless block_given?
        return unless @core_browser

        yield target

        @core_browser.user_contexts.each do |user_context|
          next if user_context.disposed?

          browser_context = browser_context_for(user_context)
          next unless browser_context

          browser_context.targets.each { |target| yield target }
        end
      end

      # @rbs predicate: ^(BrowserTarget | PageTarget | FrameTarget) -> boolish -- Predicate to match targets
      # @rbs return: (BrowserTarget | PageTarget | FrameTarget)? -- Matching target or nil
      def find_target(predicate)
        each_target do |target|
          return target if predicate.call(target)
        end
        nil
      end

      # @rbs user_context: Core::UserContext -- User context to get browser context for
      # @rbs return: BrowserContext -- Browser context
      def browser_context_for(user_context)
        return @browser_contexts[user_context.id] if @browser_contexts.key?(user_context.id)

        context = BrowserContext.new(self, user_context)
        TARGET_EVENTS.each do |event|
          context.on(event) do |target|
            @emitter.emit(event, target)
          end
        end
        user_context.once(:closed) do
          @browser_contexts.delete(user_context.id)
        end
        @browser_contexts[user_context.id] = context
      end
    end
  end
end
