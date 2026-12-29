# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Firefox BiDi API" do
  it "delivers the same console message to the page, context and browser, in order" do
    with_test_state do |page:, context:, browser:, server:, **|
      page.goto(server.empty_page)
      events = []
      listeners = [page, context, browser].map do |source|
        callback = proc { |message| events << [source, message] if message.text == "hello" }
        source.on(:console, &callback)
        [source, callback]
      end
      page.evaluate("() => console.log('hello')")
      expect(events.map(&:first)).to eq([page, context, browser])
      message = events.first.last
      expect(events.map(&:last).uniq).to eq([message])
      expect(message.page).to equal(page)
      expect(message.frame).to equal(page.main_frame)
      expect(message.worker).to be_nil
    ensure
      listeners&.each { |source, listener| source.off(:console, &listener) }
    end
  end

  it "reports main and subframe navigations without extra page load events" do
    with_test_state do |page:, server:, **|
      events = []
      %i[domcontentloaded load framenavigated framenavigatednewdocument framenavigatedsamedocument].each do |type|
        page.on(type) { |frame| events << [type, frame] }
      end
      page.goto(server.empty_page)
      page.evaluate(<<~JS)
        () => new Promise(resolve => {
          const child = document.createElement('iframe');
          child.onload = resolve;
          child.src = '/empty.html';
          document.body.appendChild(child);
        })
      JS
      expect(events.count { |type, _| type == :load }).to eq(1)
      expect(events.count { |type, _| type == :domcontentloaded }).to eq(1)
      expect(events.select { |type, _| type == :framenavigatednewdocument }.map(&:last)).to eq(page.frames)
      events.clear
      page.evaluate("() => history.pushState({}, '', '/next')")
      expect(events).to eq([[:framenavigated, page.main_frame], [:framenavigatedsamedocument, page.main_frame]])
    end
  end

  it "reports network events once per page event, with context before browser" do
    with_test_state do |page:, context:, browser:, server:, **|
      events = Hash.new { |hash, key| hash[key] = [] }
      listeners = []
      [page, context, browser].each do |source|
        %i[request response requestfinished].each do |event|
          handler = proc { |data| events[event] << [source, data] if data.url == server.empty_page }
          source.on(event, &handler)
          listeners << [source, event, handler]
        end
      end
      response = page.goto(server.empty_page)
      expect(events.keys).to eq(%i[request response requestfinished])
      events.each do |event, entries|
        # Page request callbacks run during interception finalization.
        expect(entries.map(&:first)).to contain_exactly(page, context, browser)
        expect(entries.map(&:first).reject { |source| source == page }).to eq([context, browser])
        expect(entries.map(&:last).uniq).to eq([event == :response ? response : response.request])
      end
      expect(response.request.page).to equal(page)
      expect(response.encoded_data_length).to be >= 0
      expect(response.request.as_fetch_request.path).to eq("/empty.html")
      expect(response.as_fetch_response.read).to eq(response.content)
    ensure
      listeners&.each { |source, event, callback| source.off(event, &callback) }
    end
  end

  it "filters and maps with extra arguments, retaining the timeout on clone" do
    with_test_state do |page:, **|
      locator = page.locator(function: "() => 42").set_timeout(500)
      result = locator.filter("(value, target) => value === target", 42)
                      .map("(value, a, b) => value + a + b", 1, 2).clone
      expect(result.wait).to eq(45)
      expect(result.timeout).to eq(500)
    end
  end

  it "preserves a rejected input and a selection when fill cannot find a matching value" do
    with_test_state do |page:, **|
      [0, 100].each do |threshold|
        page.set_content('<input type="number" value="42"><select><option selected>a</option></select>')
        %w[input select].each do |selector|
          expect do
            page.locator(selector).set_timeout(350).fill("invalid", typing_threshold: threshold)
          end.to raise_error(Puppeteer::Bidi::TimeoutError)
        end
        expect(page.eval_on_selector("input", "el => el.value")).to eq("42")
        expect(page.eval_on_selector("select", "el => el.value")).to eq("a")
      end
    end
  end

  it "can clear and re-register custom queries in existing and new documents" do
    with_test_state do |page:, server:, **|
      registry = Puppeteer::Bidi.custom_query_handlers
      page.set_content("<p>a</p><div>b</div>")
      registry.register("named", query_one: "(root, selector) => root.querySelector('p')")
      expect(page.eval_on_selector("named/test", "el => el.textContent")).to eq("a")
      registry.clear
      expect(registry.names).to be_empty
      registry.register("named", query_all: "(root, selector) => root.querySelectorAll('div')")
      expect(page.eval_on_selector("named/test", "el => el.textContent")).to eq("b")
      page.goto(server.empty_page)
      expect(page.query_selector_all("named/test")).to be_empty
    ensure
      registry.clear
    end
  end

  it "can install and uninstall a Firefox extension" do
    with_test_state do |browser:, **|
      path = File.expand_path("../assets/simple-extension-firefox", __dir__)
      extension = browser.install_extension(path)
      expect(extension.id).to match(/temporary-addon/)
      expect(extension.path).to eq(path)
      expect(extension).to be_enabled
    ensure
      browser.uninstall_extension(extension) if extension
    end
  end

  it "exposes exceptions alongside pageerror without claiming CDP handles" do
    with_test_state do |page:, server:, **|
      events = []
      page.once(:pageerror) { |error| events << error }
      page.once(:exception) { |exception| events << exception }
      page.goto("#{server.prefix}/error.html")
      expect(events.size).to eq(2)
      expect(events.first.message).to include("Fancy error!")
      exception = events.last
      expect(exception.text).to include("Fancy error!")
      expect(exception.name).to be_nil
      expect(exception.handle).to be_nil
      expect(exception.stack_trace.first(3).map { |entry| entry[:function_name] }).to eq(%w[c b a])
      expect(exception.location).to eq(exception.stack_trace.first)
      expect(exception.location[:url]).to include("error.html")
      expect(exception.location[:line_number]).to eq(13)
    end
  end

  it "reports primitive exceptions without a name or handle" do
    with_test_state do |page:, server:, **|
      exception = nil
      page.once(:exception) { |entry| exception = entry }
      page.goto("#{server.prefix}/error-primitive.html")
      expect(exception.name).to be_nil
      expect(exception.handle).to be_nil
    end
  end

  it "supports Space and the standard Enter code" do
    with_test_state do |page:, **|
      page.set_content("<textarea></textarea>")
      page.focus("textarea")
      page.keyboard.press("Space")
      expect(page.eval_on_selector("textarea", "el => el.value")).to eq(" ")
      page.evaluate("() => { window.onkeydown = event => window.keyCodeName = event.code; }")
      page.keyboard.press("Enter")
      expect(page.evaluate("() => window.keyCodeName")).to eq("Enter")
    end
  end

  it "returns independent viewport copies" do
    with_test_state do |page:, **|
      viewport = { width: 500, height: 600 }
      page.set_viewport(**viewport)
      viewport[:width] = 100
      page.viewport[:height] = 100
      expect(page.viewport).to eq(width: 500, height: 600)
    end
  end

  it "rejects aborted operations before they can change the page" do
    with_test_state do |page:, server:, **|
      page.goto(server.empty_page)
      signal = Puppeteer::Bidi::AbortSignal.new
      reason = RuntimeError.new("custom abort reason")
      signal.abort(reason)
      expect { page.goto("#{server.prefix}/grid.html", signal: signal) }.to raise_error { |e| expect(e).to equal(reason) }
      expect(page.url).to eq(server.empty_page)
      expect { page.set_content("<div>changed</div>", signal: signal) }.to raise_error(reason)
      expect(page.query_selector("div")).to be_nil
      expect { page.reload(signal: signal) }.to raise_error(reason)
      expect { page.wait_for_device_prompt(signal: signal) }.to raise_error(reason)
      expect { page.wait_for_file_chooser(signal: signal) }.to raise_error(reason)
      expect { page.wait_for_selector("wrong", signal: signal) }.to raise_error { |e| expect(e).to equal(reason) }
    end
  end

  it "preserves falsy reasons and custom errors while polling" do
    with_test_state do |page:, **|
      [nil, false, 0, ""].each do |reason|
        signal = Puppeteer::Bidi::AbortSignal.new
        signal.abort(reason)
        Async::Task.current.with_timeout(0.3) do
          expect { page.wait_for_function("() => false", signal: signal) }
            .to raise_error(Puppeteer::Bidi::AbortError) { |e| expect(e.reason).to equal(reason) }
        end
      end
      signal = Puppeteer::Bidi::AbortSignal.new
      reason = RuntimeError.new("custom abort reason")
      Async { sleep(0.01); signal.abort(reason) }
      expect { page.wait_for_selector("wrong", signal: signal) }.to raise_error { |e| expect(e).to equal(reason) }
      deadline = Puppeteer::Bidi::AbortSignal.timeout(10)
      expect { page.wait_for_selector("wrong", signal: deadline) }.to raise_error { |e| expect(e).to equal(deadline.reason) }
    end
  end

  it "includes the triggering operation in the navigation deadline" do
    with_test_state do |page:, server:, **|
      completed = false
      expect do
        page.wait_for_navigation(timeout: 50, wait_until: "networkidle0") do
          sleep 0.2
          completed = true
        end
      end.to raise_error(Puppeteer::Bidi::TimeoutError, /Navigation timeout of 50 ms exceeded/)
      expect(completed).to be(false)
      expect(page.goto(server.empty_page).status).to eq(200)
    end
  end

  it "passes special numbers and large integers into new documents" do
    with_test_state do |page:, server:, **|
      page.evaluate_on_new_document(<<~JS, Float::NAN, Float::INFINITY, -Float::INFINITY, -0.0, 2**64)
        (nan, pos, neg, zero, big) => {
          window.special = [Number.isNaN(nan), pos === Infinity, neg === -Infinity,
            Object.is(zero, -0), big === 18446744073709551616n];
        }
      JS
      page.goto(server.empty_page)
      expect(page.evaluate("() => window.special")).to eq([true] * 5)
    end
  end

  it "returns indexed string properties and no properties for a number" do
    with_test_state do |page:, **|
      number = page.evaluate_handle("() => 42")
      expect(number.get_properties).to be_empty
      string = page.evaluate_handle("() => 'ab'")
      properties = string.get_properties
      expect(properties.size).to eq(2)
      expect(properties.fetch("0").json_value).to eq("a")
      expect(properties.fetch("1").json_value).to eq("b")
    ensure
      properties&.each_value(&:dispose)
      number&.dispose
      string&.dispose
    end
  end

  def post_bytes(page, server, bytes)
    page.goto(server.empty_page)
    server.set_route("/post") { |_request, writer| writer.finish }
    page.wait_for_request("#{server.prefix}/post") do
      page.evaluate(<<~JS, bytes)
        bytes => fetch('./post', {method: 'POST', body: new Uint8Array(bytes)})
      JS
    end
  end

  it "returns the original binary POST body for concurrent readers" do
    with_test_state do |page:, server:, **|
      bytes = [0, 255, 128, 10, 200, 1]
      request = post_bytes(page, server, bytes)
      expect(request.has_post_data?).to be(true)
      readers = [Async { request.content }, Async { request.as_fetch_request.read }]
      expect(readers.map(&:wait)).to eq([bytes.pack("C*")] * 2)
    end
  end

  it "decodes an invalid UTF-8 POST body using replacement characters" do
    with_test_state do |page:, server:, **|
      request = post_bytes(page, server, [104, 101, 108, 108, 111, 0, 255])
      expect(request.has_post_data?).to be(true)
      expect(request.fetch_post_data).to eq("hello\x00\uFFFD")
    end
  end

  it "closes a page through its target and rejects closing a browser target" do
    with_test_state do |browser:, context:, **|
      target = browser.target
      expect(target).not_to be_unloaded
      expect { target.close }.to raise_error(Puppeteer::Bidi::UnsupportedOperationError)
      page = context.new_page
      expect(page.target).not_to be_unloaded
      page.target.close
      expect(page).to be_closed
    end
  end

  it "clears permission and geolocation overrides and sends zero accuracy by default" do
    with_test_state do |page:, context:, server:, **|
      page.goto(server.empty_page)
      state = "async () => (await navigator.permissions.query({name: 'geolocation'})).state"
      context.set_permission(server.prefix, { permission: { name: "geolocation" }, state: "granted" })
      expect(page.evaluate(state)).to eq("granted")
      page.set_geolocation(longitude: 10, latitude: 10)
      accuracy = page.evaluate(<<~JS)
        () => new Promise((resolve, reject) => navigator.geolocation.getCurrentPosition(
          position => resolve(position.coords.accuracy), reject, {timeout: 3000}))
      JS
      expect(accuracy).to eq(0)
      page.set_geolocation(nil)
      context.clear_permission_overrides
      expect(page.evaluate(state)).to eq("prompt")
    end
  end

  it "releases the mouse button when the dragged node is replaced before drop" do
    with_test_state do |page:, **|
      page.set_content(<<~HTML)
        <div id="drag">drag me</div>
        <div id="drop">drop here</div>
        <script>
          let rerendered = false;
          document.addEventListener('mousemove', () => {
            if (rerendered) return;
            rerendered = true;
            const drag = document.getElementById('drag');
            drag.replaceWith(drag.cloneNode(true));
          });
        </script>
      HTML
      source = page.query_selector("#drag")
      target = page.query_selector("#drop")
      source.drag(target)
      expect { target.drop(source) }.to raise_error(Puppeteer::Bidi::Error, /detached/)
      expect(page.mouse).not_to be_dragging
      page.evaluate(<<~JS)
        () => {
          globalThis.buttons = undefined;
          document.addEventListener('mousemove', event => {
            globalThis.buttons = event.buttons;
          }, {once: true});
        }
      JS
      page.mouse.move(20, 20)
      expect(page.evaluate("() => globalThis.buttons")).to eq(0)
    end
  end
end
