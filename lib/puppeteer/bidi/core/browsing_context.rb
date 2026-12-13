# frozen_string_literal: true
# rbs_inline: enabled

module Puppeteer
  module Bidi
    module Core
      # BrowsingContext represents a browsing context (tab, window, or iframe)
      class BrowsingContext < EventEmitter
        include Disposable::DisposableMixin

        # Create a browsing context
        # @rbs user_context: UserContext -- Parent user context
        # @rbs parent: BrowsingContext? -- Parent browsing context
        # @rbs id: String -- Context ID
        # @rbs url: String -- Initial URL
        # @rbs original_opener: String? -- Original opener context ID
        # @rbs client_window: String -- Client window ID
        # @rbs return: BrowsingContext -- New browsing context
        def self.from(user_context, parent, id, url, original_opener, client_window)
          context = new(user_context, parent, id, url, original_opener, client_window)
          context.send(:initialize_context)
          context
        end

        attr_reader :id, :user_context, :parent, :original_opener, :default_realm, :navigation,
                    :window_id

        def initialize(user_context, parent, id, url, original_opener, client_window)
          super()
          @user_context = user_context
          @parent = parent
          @id = id
          @url = url
          @original_opener = original_opener
          @window_id = client_window
          @reason = nil
          @disposables = Disposable::DisposableStack.new
          @children = {}
          @realms = {}
          @inflight_request_ids = {}
          @navigation = nil
          @emulation_state = { javascript_enabled: true }
          @client_hints_are_set = false

          @default_realm = WindowRealm.from(self)
          @default_realm.on(:worker) { |worker| emit(:worker, worker) }
        end

        # Check if the context is closed
        def closed?
          !@reason.nil?
        end

        alias disposed? closed?

        # Get the current URL
        # @rbs return: String -- Current URL
        def url
          @url
        end

        # Get child browsing contexts
        # @rbs return: Array[BrowsingContext] -- Child contexts
        def children
          @children.values
        end

        # Get all realms in this context
        # @rbs return: Array[WindowRealm] -- All realms
        def realms
          [@default_realm] + @realms.values
        end

        # Get the top-level browsing context
        # @rbs return: BrowsingContext -- Top-level context
        def top
          context = self
          while context.parent
            context = context.parent
          end
          context
        end

        # Activate this browsing context
        def activate
          raise BrowsingContextClosedError, @reason if closed?
          session.async_send_command('browsingContext.activate', { context: @id })
        end

        # Navigate to a URL
        # @rbs url: String -- URL to navigate to
        # @rbs wait: String? -- Wait condition ('none', 'interactive', 'complete')
        # @rbs return: Async::Task[untyped]
        def navigate(url, wait: nil)
          Async do
            raise BrowsingContextClosedError, @reason if closed?
            params = { context: @id, url: url }
            params[:wait] = wait if wait
            result = session.async_send_command('browsingContext.navigate', params).wait
            # URL will be updated via browsingContext.load event
            result
          end
        end

        # Reload the page
        # @rbs **options: untyped -- Reload options
        # @rbs return: Async::Task[untyped]
        def reload(**options)
          raise BrowsingContextClosedError, @reason if closed?
          session.async_send_command('browsingContext.reload', options.merge(context: @id))
        end

        # Capture a screenshot
        # @rbs **options: untyped -- Screenshot options
        # @rbs return: Async::Task[String] -- Base64-encoded image data
        def capture_screenshot(**options)
          raise BrowsingContextClosedError, @reason if closed?
          Async do
            result = session.async_send_command('browsingContext.captureScreenshot', options.merge(context: @id)).wait
            result['data']
          end
        end

        # Print to PDF
        # @rbs **options: untyped -- Print options
        # @rbs return: Async::Task[String] -- Base64-encoded PDF data
        def print(**options)
          raise BrowsingContextClosedError, @reason if closed?
          Async do
            result = session.async_send_command('browsingContext.print', options.merge(context: @id)).wait
            result['data']
          end
        end

        # Start a screencast of this browsing context
        # Absent keys are omitted from the protocol payload.
        # @rbs audio: bool? -- Whether to record audio
        # @rbs video: Hash[Symbol, untyped]? -- Video constraints (:width, :height, :frameRate)
        # @rbs return: Async::Task[Hash[String, untyped]] -- Screencast id and file path
        def start_screencast(audio: nil, video: nil)
          raise BrowsingContextClosedError, @reason if closed?
          params = { context: @id }
          params[:audio] = audio unless audio.nil?
          params[:video] = video unless video.nil?
          session.async_send_command('browsingContext.startScreencast', params)
        end

        # Stop a running screencast
        # @rbs screencast: String -- Screencast id from start_screencast
        # @rbs return: Async::Task[Hash[String, untyped]] -- Result file path and error, if any
        def stop_screencast(screencast)
          raise BrowsingContextClosedError, @reason if closed?
          session.async_send_command('browsingContext.stopScreencast', { screencast: screencast })
        end

        # Close this browsing context
        # @rbs prompt_unload: bool -- Whether to prompt before unload
        # @rbs return: Async::Task[void]
        def close(prompt_unload: false)
          raise BrowsingContextClosedError, @reason if closed?
          session.async_send_command('browsingContext.close', {
            context: @id,
            promptUnload: prompt_unload
          })
        end

        # Traverse history
        # @rbs delta: Integer -- Number of steps to go back (negative) or forward (positive)
        # @rbs return: Async::Task[untyped]
        def traverse_history(delta)
          raise BrowsingContextClosedError, @reason if closed?
          session.async_send_command('browsingContext.traverseHistory', {
            context: @id,
            delta: delta
          })
        end

        # Handle a user prompt
        # @rbs **options: untyped -- Prompt handling options
        # @rbs return: Async::Task[untyped]
        def handle_user_prompt(**options)
          raise BrowsingContextClosedError, @reason if closed?
          session.async_send_command('browsingContext.handleUserPrompt', options.merge(context: @id))
        end

        # Set viewport
        # @rbs **options: untyped -- Viewport options
        # @rbs return: Async::Task[untyped]
        def set_viewport(**options)
          raise BrowsingContextClosedError, @reason if closed?
          session.async_send_command('browsingContext.setViewport', options.merge(context: @id))
        end

        # Set touch override
        # @rbs max_touch_points: Integer? -- Max touch points, nil to disable
        # @rbs return: Async::Task[untyped]
        def set_touch_override(max_touch_points)
          raise BrowsingContextClosedError, @reason if closed?
          session.async_send_command('emulation.setTouchOverride', {
            contexts: [@id],
            maxTouchPoints: max_touch_points
          })
        end

        # Perform input actions
        # @rbs actions: Array[Hash[String, untyped]] -- Input actions
        # @rbs return: Async::Task[untyped]
        def perform_actions(actions)
          raise BrowsingContextClosedError, @reason if closed?
          session.async_send_command('input.performActions', {
            context: @id,
            actions: actions
          })
        end

        # Release input actions
        def release_actions
          raise BrowsingContextClosedError, @reason if closed?
          session.async_send_command('input.releaseActions', { context: @id })
        end

        # Set cache behavior
        # @rbs cache_behavior: String -- 'default' or 'bypass'
        # @rbs return: Async::Task[untyped]
        def set_cache_behavior(cache_behavior)
          raise BrowsingContextClosedError, @reason if closed?
          session.async_send_command('network.setCacheBehavior', {
            contexts: [@id],
            cacheBehavior: cache_behavior
          })
        end

        # Create a sandboxed window realm
        # @rbs sandbox: String -- Sandbox name
        # @rbs return: WindowRealm -- New realm
        def create_window_realm(sandbox)
          raise BrowsingContextClosedError, @reason if closed?
          realm = WindowRealm.from(self, sandbox)
          realm.on(:worker) do |worker_realm|
            emit(:worker, worker_realm)
          end
          realm
        end

        # Add a preload script to this context
        # @rbs function_declaration: String -- JavaScript function
        # @rbs **options: untyped -- Script options
        # @rbs return: Async::Task[String] -- Script ID
        def add_preload_script(function_declaration, **options)
          raise BrowsingContextClosedError, @reason if closed?
          user_context.browser.add_preload_script(
            function_declaration,
            **options.merge(contexts: [self])
          )
        end

        # Remove a preload script
        # @rbs script: String -- Script ID
        # @rbs return: Async::Task[untyped]
        def remove_preload_script(script)
          raise BrowsingContextClosedError, @reason if closed?
          user_context.browser.remove_preload_script(script)
        end

        # Add network intercept
        # @rbs **options: untyped -- Intercept options
        # @rbs return: Async::Task[String] -- Intercept ID
        def add_intercept(**options)
          raise BrowsingContextClosedError, @reason if closed?
          Async do
            result = session.async_send_command('network.addIntercept', options.merge(contexts: [@id])).wait
            result['intercept']
          end
        end

        # Set extra HTTP headers for this context
        # @rbs headers: Hash[String, String] -- Extra headers
        # @rbs return: Async::Task[untyped]
        def set_extra_http_headers(headers)
          raise BrowsingContextClosedError, @reason if closed?

          normalized = headers.map do |key, value|
            {
              name: key.to_s.downcase,
              value: { type: 'string', value: value.to_s }
            }
          end

          session.async_send_command('network.setExtraHeaders', {
            contexts: [@id],
            headers: normalized
          })
        end

        # Get cookies
        # @rbs **options: untyped -- Cookie filter options
        # @rbs return: Async::Task[Array[Hash[String, untyped]]] -- Cookies
        def get_cookies(**options)
          raise BrowsingContextClosedError, @reason if closed?
          params = options.dup
          params[:partition] = {
            type: 'context',
            context: @id
          }
          Async do
            result = session.async_send_command('storage.getCookies', params).wait
            result['cookies']
          end
        end

        # Set a cookie
        # @rbs cookie: Hash[String, untyped] -- Cookie data
        # @rbs return: Async::Task[untyped]
        def set_cookie(cookie)
          raise BrowsingContextClosedError, @reason if closed?
          session.async_send_command('storage.setCookie', {
            cookie: cookie,
            partition: {
              type: 'context',
              context: @id
            }
          })
        end

        # Delete cookies
        # @rbs *cookie_filters: Hash[String, untyped] -- Cookie filters
        # @rbs return: Async::Task[untyped]
        def delete_cookie(*cookie_filters)
          raise BrowsingContextClosedError, @reason if closed?
          Async do
            tasks = cookie_filters.map do |filter|
              session.async_send_command('storage.deleteCookies', {
                filter: filter,
                partition: {
                  type: 'context',
                  context: @id
                }
              })
            end

            AsyncUtils.promise_all(*tasks).wait unless tasks.empty?
          end
        end

        # Set geolocation override
        # @rbs **options: untyped -- Geolocation options
        # @rbs return: Async::Task[untyped]
        def set_geolocation_override(**options)
          raise BrowsingContextClosedError, @reason if closed?
          raise 'Missing coordinates' unless options.key?(:coordinates)

          session.async_send_command('emulation.setGeolocationOverride', {
            coordinates: options[:coordinates],
            contexts: [@id]
          })
        end

        # Set user agent override
        # @rbs user_agent: String? -- User agent string or nil to restore original
        # @rbs return: Async::Task[void]
        def set_user_agent(user_agent)
          raise BrowsingContextClosedError, @reason if closed?

          session.async_send_command("emulation.setUserAgentOverride", {
            userAgent: user_agent,
            contexts: [@id]
          })
        end

        # Set client hints override
        # @rbs client_hints: Hash[String, untyped]? -- Client hints metadata, nil to restore
        # @rbs return: Async::Task[void]
        def set_client_hints_override(client_hints)
          Async do
            raise BrowsingContextClosedError, @reason if closed?
            if client_hints.nil? && !@client_hints_are_set
              # Avoid calling unsupported command if no override has ever been set.
              next
            end

            @client_hints_are_set = true
            session.async_send_command('userAgentClientHints.setClientHintsOverride', {
              clientHints: client_hints,
              contexts: [@id]
            }).wait
          end
        end

        # Set timezone override
        # @rbs timezone_id: String? -- Timezone ID
        # @rbs return: Async::Task[untyped]
        def set_timezone_override(timezone_id = nil)
          raise BrowsingContextClosedError, @reason if closed?

          # Remove GMT prefix for interop between CDP and BiDi
          timezone_id = timezone_id&.sub(/\AGMT(?=[+-])/, '')

          session.async_send_command('emulation.setTimezoneOverride', {
            timezone: timezone_id,
            contexts: [@id]
          })
        end

        # Set locale override
        # @rbs locale: String? -- Locale, or nil to restore the default
        # @rbs return: Async::Task[void]
        def set_locale_override(locale = nil)
          raise BrowsingContextClosedError, @reason if closed?

          session.async_send_command("emulation.setLocaleOverride", {
            locale: locale,
            contexts: [@id]
          })
        end

        # Set files on an input element
        # @rbs element: Hash[String, untyped] -- Element reference
        # @rbs files: Array[String] -- File paths
        # @rbs return: Async::Task[untyped]
        def set_files(element, files)
          raise BrowsingContextClosedError, @reason if closed?
          session.async_send_command('input.setFiles', {
            context: @id,
            element: element,
            files: files
          })
        end

        # Locate nodes in the context
        # @rbs locator: Hash[String, untyped] -- Node locator
        # @rbs start_nodes: Array[Hash[String, untyped]] -- Starting nodes
        # @rbs return: Async::Task[Array[Hash[String, untyped]]] -- Located nodes
        def locate_nodes(locator, start_nodes = [])
          Async do
            raise BrowsingContextClosedError, @reason if closed?
            params = {
              context: @id,
              locator: locator
            }
            params[:startNodes] = start_nodes unless start_nodes.empty?

            result = session.async_send_command('browsingContext.locateNodes', params).wait
            result['nodes']
          end
        end

        # Set JavaScript enabled state
        # @rbs enabled: bool -- Whether JavaScript is enabled
        # @rbs return: Async::Task[void]
        def set_javascript_enabled(enabled)
          Async do
            raise BrowsingContextClosedError, @reason if closed?
            session.async_send_command('emulation.setScriptingEnabled', {
              enabled: enabled ? nil : false,
              contexts: [@id]
            }).wait
            @emulation_state[:javascript_enabled] = enabled
          end
        end

        # Check if JavaScript is enabled
        # @rbs return: bool -- Whether JavaScript is enabled
        def javascript_enabled?
          @emulation_state[:javascript_enabled]
        end

        # Subscribe to events for this context
        # @rbs events: Array[String] -- Event names
        # @rbs return: void
        def subscribe(events)
          raise BrowsingContextClosedError, @reason if closed?
          session.subscribe(events, [@id])
        end

        # Add interception for this context
        # @rbs events: Array[String] -- Event names
        # @rbs return: void
        def add_interception(events)
          raise BrowsingContextClosedError, @reason if closed?
          session.subscribe(events, [@id])
        end

        DEVICE_PROMPT_EVENT = "bluetooth.requestDevicePromptUpdated"

        def wait_for_device_prompt(timeout)
          raise BrowsingContextClosedError, @reason if closed?

          AsyncUtils.async_timeout(timeout, -> do
            result = Async::Promise.new
            listener = proc do |event|
              result.resolve(event) if event["context"] == @id && !result.resolved?
            end
            closed = proc { |reason| result.reject(BrowsingContextClosedError.new(reason)) unless result.resolved? }
            session.on(DEVICE_PROMPT_EVENT, &listener)
            once(:closed, &closed)
            begin
              @device_prompt_lock ||= Async::Semaphore.new(1)
              @device_prompt_lock.acquire do
                unless @device_prompt_enabled
                  session.subscribe([DEVICE_PROMPT_EVENT], [@id]).wait
                  @device_prompt_enabled = true
                end
              end
              result.wait
            ensure
              session.off(DEVICE_PROMPT_EVENT, &listener)
              off(:closed, &closed)
            end
          end)
        end

        def handle_device_prompt(prompt, device = nil)
          raise BrowsingContextClosedError, @reason if closed?

          params = { context: @id, prompt: prompt, accept: !device.nil? }
          params[:device] = device unless device.nil?
          session.async_send_command("bluetooth.handleRequestDevicePrompt", params)
        end

        # Override dispose to emit :closed event before setting @disposed = true
        # This is needed because EventEmitter#emit returns early if @disposed is true
        def dispose
          return if disposed?

          @reason ||= 'Browsing context already closed, probably because the user context closed.'
          emit(:closed, @reason)

          super # This sets @disposed = true and calls perform_dispose
        end

        protected

        def perform_dispose
          dispose_children('Parent browsing context was disposed')

          begin
            @default_realm.dispose unless @default_realm&.disposed?
          rescue StandardError
            # Ignore realm disposal failures during shutdown
          end

          @realms.values.each do |realm|
            begin
              realm.dispose unless realm.disposed?
            rescue StandardError
              # Ignore per-realm cleanup errors
            end
          end
          @realms.clear

          @disposables.dispose
          super
        end

        private

        def session
          @user_context.browser.session
        end

        def initialize_context
          # Listen for user context closure
          listen(@user_context, :closed) do |reason|
            dispose_context("Browsing context already closed: #{reason}")
          end

          # Listen for various browsing context events
          setup_event_listeners
        end

        def setup_event_listeners
          # Context destroyed
          listen(session, 'browsingContext.contextDestroyed') do |info|
            next unless info['context'] == @id
            dispose_children('Parent browsing context was disposed')
            dispose_context('Browsing context already closed.')
          end

          # Child context created
          listen(session, 'browsingContext.contextCreated') do |info|
            next unless info['parent'] == @id

            child_context = BrowsingContext.from(
              @user_context,
              self,
              info['context'],
              info['url'],
              info['originalOpener'],
              info['clientWindow'] || @window_id
            )

            @children[child_context.id] = child_context

            child_context.once(:closed) do
              @children.delete(child_context.id)
            end

            emit(:browsingcontext, child_context)
          end

          listen(session, "browsingContext.navigationCommitted") do |info|
            next unless info["context"] == @id

            emit(:navigation_committed, info["navigation"])
          end

          # History updated
          listen(session, 'browsingContext.historyUpdated') do |info|
            next unless info['context'] == @id
            @url = info['url']
            emit(:history_updated, nil)
          end

          # Fragment navigated (anchor links, hash changes)
          listen(session, 'browsingContext.fragmentNavigated') do |info|
            next unless info['context'] == @id
            @url = info['url']
            emit(:fragment_navigated, nil)
          end

          # DOM content loaded
          listen(session, 'browsingContext.domContentLoaded') do |info|
            next unless info['context'] == @id
            @url = info['url']
            emit(:dom_content_loaded, nil)
          end

          # Page loaded
          listen(session, 'browsingContext.load') do |info|
            next unless info['context'] == @id
            @url = info['url']
            emit(:load, nil)
          end

          # Navigation started
          listen(session, 'browsingContext.navigationStarted') do |info|
            next unless info['context'] == @id

            # Skip if navigation hasn't finished
            next if @navigation && !@navigation.disposed?

            # Create new navigation
            @navigation = Navigation.from(self, info["navigation"])

            # Listen for navigation completion events to update URL
            # Puppeteer: for (const eventName of ['fragment', 'failed', 'aborted'])
            [:fragment, :failed, :aborted].each do |event_name|
              @navigation.once(event_name) do |data|
                @url = data[:url]
              end
            end

            # Emit navigation event for subscribers (e.g., Frame#wait_for_navigation)
            emit(:navigation, @navigation)
          end

          # Network events
          listen(session, 'network.beforeRequestSent') do |event|
            next unless event['context'] == @id

            first_event_for_request = track_inflight_request(event)
            next if event['redirectCount'].to_i > 0
            next unless first_event_for_request

            request = Request.from(self, event)
            emit(:request, request)
          end

          listen(session, 'network.responseCompleted') do |event|
            next unless event['context'] == @id

            finish_inflight_request(event)
          end

          listen(session, 'network.fetchError') do |event|
            next unless event['context'] == @id

            finish_inflight_request(event)
          end

          # Log entries
          listen(session, 'log.entryAdded') do |entry|
            next unless entry.dig('source', 'context') == @id
            emit(:log, entry)
          end

          # User prompts
          listen(session, 'browsingContext.userPromptOpened') do |info|
            next unless info['context'] == @id

            user_prompt = UserPrompt.from(self, info)
            emit(:userprompt, user_prompt)
          end

          # File dialog
          listen(session, 'input.fileDialogOpened') do |info|
            next unless info['context'] == @id
            emit(:filedialogopened, info)
          end
        end

        # Redirects and authentication retries are forwarded by Request itself.
        def track_inflight_request(event)
          key = inflight_request_key(event)
          return false unless key && !@inflight_request_ids.key?(key)

          @inflight_request_ids[key] = true
        end

        def finish_inflight_request(event)
          @inflight_request_ids.delete(inflight_request_key(event))
        end

        def inflight_request_key(event)
          request_id = event.dig('request', 'request')
          return nil unless request_id

          [request_id, event['redirectCount'].to_i]
        end

        def dispose_children(reason)
          @children.values.each do |child|
            next if child.closed?
            child.send(:dispose_context, reason)
          end
        end

        def dispose_context(reason)
          # IMPORTANT: Set @reason AFTER calling dispose to avoid early return
          # dispose checks disposed? which is aliased to closed?, and closed? returns !@reason.nil?
          dispose
          @reason = reason
        end
      end
    end
  end
end
