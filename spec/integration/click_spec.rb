# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Page.click' do
  it 'should click the button' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/button.html")
      page.click('button')
      expect(page.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  it 'should click svg' do
    with_test_state do |page:, **|
      page.set_content(<<~HTML)
        <svg height="100" width="100">
          <circle onclick="javascript:window.__CLICKED=42"
                  cx="50" cy="50" r="40"
                  stroke="black" stroke-width="3" fill="red" />
        </svg>
      HTML
      page.click('circle')
      expect(page.evaluate('() => globalThis.__CLICKED')).to eq(42)
    end
  end

  it 'should click the button if window.Node is removed' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/button.html")
      page.evaluate('() => delete window.Node')
      page.click('button')
      expect(page.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  it 'should click on a span with an inline element inside' do
    with_test_state do |page:, **|
      page.set_content(<<~HTML)
        <style>
          span::before {
            content: 'q';
          }
        </style>
        <span onclick="javascript:window.CLICKED=42"></span>
      HTML
      page.click('span')
      expect(page.evaluate('() => globalThis.CLICKED')).to eq(42)
    end
  end

  it 'should not throw UnhandledPromiseRejection when page closes' do
    with_test_state do |page:, **|
      skip 'Browser.new_page not yet implemented'

      new_page = page.browser.new_page
      # This should not throw
      begin
        new_page.close
        new_page.mouse.click(1, 2)
      rescue StandardError
        # Expected to fail, but should not throw UnhandledPromiseRejection
      end
    end
  end

  it 'should click the button after navigation' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/button.html")
      page.click('button')
      page.goto("#{server.prefix}/input/button.html")
      page.click('button')
      expect(page.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  it 'should click with disabled javascript' do
    with_test_state do |page:, server:, **|
      # Firefox does not yet support browsingContext.setScriptingEnabled BiDi command
      pending 'browsingContext.setScriptingEnabled not supported by Firefox yet'

      page.set_javascript_enabled(false)
      page.goto("#{server.prefix}/wrappedlink.html")
      page.click('a')
      # wait_for_navigation is called implicitly
      expect(page.url).to eq("#{server.prefix}/wrappedlink.html#clicked")
    end
  end

  it 'should scroll and click with disabled javascript' do
    with_test_state do |page:, server:, **|
      # Firefox does not yet support browsingContext.setScriptingEnabled BiDi command
      pending 'browsingContext.setScriptingEnabled not supported by Firefox yet'

      page.set_javascript_enabled(false)
      page.goto("#{server.prefix}/wrappedlink.html")
      body = page.wait_for_selector('body')
      body.evaluate("el => { el.style.paddingTop = '3000px'; }")
      page.click('a')
      # wait_for_navigation is called implicitly
      expect(page.url).to eq("#{server.prefix}/wrappedlink.html#clicked")
    end
  end

  it 'should click when one of inline box children is outside of viewport' do
    with_test_state do |page:, **|
      page.set_content(<<~HTML)
        <style>
          i {
            position: absolute;
            top: -1000px;
          }
        </style>
        <span onclick="javascript:window.CLICKED = 42;"><i>woof</i><b>doggo</b></span>
      HTML
      page.click('span')
      expect(page.evaluate('() => globalThis.CLICKED')).to eq(42)
    end
  end

  it 'should select the text by triple clicking' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/textarea.html")
      page.focus('textarea')
      text = "This is the text that we are going to try to select. Let's see how it goes."
      page.keyboard.type(text)

      page.evaluate(<<~JS)
        () => {
          window.clicks = [];
          window.addEventListener('click', event => window.clicks.push(event.detail));
        }
      JS

      page.click('textarea', count: 3)

      # Verify click details (1, 2, 3 for single, double, triple click)
      clicks = page.evaluate('() => window.clicks')
      expect(clicks).to eq([1, 2, 3])

      # Verify text selection
      result = page.evaluate(<<~JS)
        () => {
          const textarea = document.querySelector('textarea');
          return textarea.value.substring(
            textarea.selectionStart,
            textarea.selectionEnd
          );
        }
      JS
      expect(result).to eq(text)
    end
  end

  it 'should click offscreen buttons' do
    with_test_state do |page:, server:, **|
      skip 'page.on("console") not yet implemented'

      page.goto("#{server.prefix}/offscreenbuttons.html")
      messages = []
      page.on('console') do |msg|
        messages << msg.text if msg.type == 'log'
      end

      11.times do |i|
        page.evaluate('() => window.scrollTo(0, 0)')
        page.click("#btn#{i}")
      end

      expect(messages).to eq([
        'button #0 clicked',
        'button #1 clicked',
        'button #2 clicked',
        'button #3 clicked',
        'button #4 clicked',
        'button #5 clicked',
        'button #6 clicked',
        'button #7 clicked',
        'button #8 clicked',
        'button #9 clicked',
        'button #10 clicked'
      ])
    end
  end

  it 'should click half-offscreen elements' do
    with_test_state do |page:, **|
      page.set_content(<<~HTML)
        <!DOCTYPE html>
        <style>
          body { overflow: hidden; }
          #target {
            width: 200px;
            height: 200px;
            background: red;
            position: fixed;
            left: -150px;
            top: -150px;
          }
        </style>
        <div id="target" onclick="window.CLICKED=true;"></div>
      HTML

      page.click('#target')
      expect(page.evaluate('() => globalThis.CLICKED')).to be true

      element = page.query_selector('#target')
      bounding_box = element.bounding_box
      expect(bounding_box.width).to eq(200)
      expect(bounding_box.height).to eq(200)
      expect(bounding_box.x).to eq(-150)
      expect(bounding_box.y).to eq(-150)

      clickable_point = element.clickable_point
      expect(clickable_point.x).to eq(25)
      expect(clickable_point.y).to eq(25)
    end
  end

  it 'should click wrapped links' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/wrappedlink.html")
      page.click('a')
      expect(page.evaluate('() => globalThis.__clicked')).to be true
    end
  end

  it 'should click on checkbox input and toggle' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/checkbox.html")
      expect(page.evaluate('() => globalThis.result.check')).to be_nil
      page.click('input#agree')
      expect(page.evaluate('() => globalThis.result.check')).to be true
      expect(page.evaluate('() => globalThis.result.events')).to eq(
        %w[mouseover mouseenter mousemove mousedown mouseup click input change]
      )
      page.click('input#agree')
      expect(page.evaluate('() => globalThis.result.check')).to be false
    end
  end

  it 'should click on checkbox label and toggle' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/checkbox.html")
      expect(page.evaluate('() => globalThis.result.check')).to be_nil
      page.click('label[for="agree"]')
      expect(page.evaluate('() => globalThis.result.check')).to be true
      expect(page.evaluate('() => globalThis.result.events')).to eq(%w[click input change])
      page.click('label[for="agree"]')
      expect(page.evaluate('() => globalThis.result.check')).to be false
    end
  end

  it 'should fail to click a missing button' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/button.html")
      expect {
        page.click('button.does-not-exist')
      }.to raise_error(Puppeteer::Bidi::SelectorNotFoundError, /button\.does-not-exist/)
    end
  end

  it 'should not hang with touch-enabled viewports' do
    with_test_state do |page:, **|
      # @see https://github.com/puppeteer/puppeteer/issues/161
      # Equivalent to KnownDevices['iPhone 6'].viewport in upstream spec.
      page.set_viewport(
        width: 375,
        height: 667,
        device_scale_factor: 2,
        is_mobile: true,
        has_touch: true,
        is_landscape: false
      )
      page.mouse.down
      page.mouse.move(100, 10)
      page.mouse.up
    end
  end

  it 'should scroll and click the button' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/scrollable.html")
      page.click('#button-5')
      expect(page.evaluate("() => document.querySelector('#button-5').textContent")).to eq('clicked')
      page.click('#button-80')
      expect(page.evaluate("() => document.querySelector('#button-80').textContent")).to eq('clicked')
    end
  end

  it 'should double click the button' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/button.html")
      page.evaluate(<<~JS)
        () => {
          globalThis.double = false;
          const button = document.querySelector('button');
          button.addEventListener('dblclick', () => {
            globalThis.double = true;
          });
        }
      JS

      button = page.query_selector('button')
      button.click(count: 2)
      expect(page.evaluate('double')).to be true
      expect(page.evaluate('result')).to eq('Clicked')
    end
  end

  it 'should double click multiple times' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/button.html")
      page.evaluate(<<~JS)
        () => {
          globalThis.count = 0;
          const button = document.querySelector('button');
          button.addEventListener('dblclick', () => {
            globalThis.count++;
          });
        }
      JS

      button = page.query_selector('button')
      button.click(count: 2)
      button.click(count: 2)
      expect(page.evaluate('count')).to eq(2)
    end
  end

  it 'should click a partially obscured button' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/button.html")
      page.evaluate(<<~JS)
        () => {
          const button = document.querySelector('button');
          button.textContent = 'Some really long text that will go offscreen';
          button.style.position = 'absolute';
          button.style.left = '368px';
        }
      JS

      page.click('button')
      expect(page.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  it 'should click a rotated button' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/rotatedButton.html")
      page.click('button')
      expect(page.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  it 'should fire contextmenu event on right click' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/scrollable.html")
      page.click('#button-8', button: 'right')
      expect(page.evaluate("() => document.querySelector('#button-8').textContent")).to eq('context menu')
    end
  end

  it 'should fire aux event on middle click' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/scrollable.html")
      page.click('#button-8', button: 'middle')
      expect(page.evaluate("() => document.querySelector('#button-8').textContent")).to eq('aux click')
    end
  end

  it 'should fire back click' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/scrollable.html")
      page.click('#button-8', button: 'back')
      expect(page.evaluate("() => document.querySelector('#button-8').textContent")).to eq('back click')
    end
  end

  it 'should fire forward click' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/scrollable.html")
      page.click('#button-8', button: 'forward')
      expect(page.evaluate("() => document.querySelector('#button-8').textContent")).to eq('forward click')
    end
  end

  it 'should click links which cause navigation' do
    with_test_state do |page:, server:, **|
      page.set_content("<a href=\"#{server.empty_page}\">empty.html</a>")
      # This should not hang
      page.click('a')
    end
  end

  it 'should click the button inside an iframe' do
    with_test_state do |page:, server:, **|
      skip 'Frame support not yet implemented'

      page.goto(server.empty_page)
      page.set_content('<div style="width:100px;height:100px">spacer</div>')
      # attach_frame helper would be needed
      page.evaluate(<<~JS, server.prefix)
        (prefix) => {
          const frame = document.createElement('iframe');
          frame.id = 'button-test';
          frame.src = prefix + '/input/button.html';
          document.body.appendChild(frame);
          return new Promise(resolve => frame.onload = resolve);
        }
      JS

      frame = page.frames[1]
      button = frame.query_selector('button')
      button.click
      expect(frame.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  it 'should click the button with fixed position inside an iframe' do
    with_test_state do |page:, server:, **|
      skip 'Frame support not yet implemented'

      page.goto(server.empty_page)
      page.set_viewport(width: 500, height: 500)
      page.set_content('<div style="width:100px;height:2000px">spacer</div>')
      page.evaluate(<<~JS, server.cross_process_prefix)
        (prefix) => {
          const frame = document.createElement('iframe');
          frame.id = 'button-test';
          frame.src = prefix + '/input/button.html';
          document.body.appendChild(frame);
          return new Promise(resolve => frame.onload = resolve);
        }
      JS

      frame = page.frames[1]
      frame.eval_on_selector('button', "button => button.style.setProperty('position', 'fixed')")
      frame.click('button')
      expect(frame.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  it 'should click the button with deviceScaleFactor set' do
    with_test_state do |page:, server:, **|
      skip 'Frame support not yet implemented'

      page.set_viewport(width: 400, height: 400, device_scale_factor: 5)
      expect(page.evaluate('() => window.devicePixelRatio')).to eq(5)
      page.set_content('<div style="width:100px;height:100px">spacer</div>')
      page.evaluate(<<~JS, server.prefix)
        (prefix) => {
          const frame = document.createElement('iframe');
          frame.id = 'button-test';
          frame.src = prefix + '/input/button.html';
          document.body.appendChild(frame);
          return new Promise(resolve => frame.onload = resolve);
        }
      JS

      frame = page.frames[1]
      button = frame.query_selector('button')
      button.click
      expect(frame.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end
  # Mirrors the html template in upstream test/src/utils.ts.
  def html(body)
    <<~HTML
      <!DOCTYPE html>
      <html lang="en">
        <head>
          <meta charset="UTF-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1.0" />
          <title>My test page</title>
        </head>
        <body>
          #{body}
        </body>
      </html>
    HTML
  end

  it "should scroll the element into view when a sticky element covers it" do
    with_test_state do |page:, **|
      page.set_viewport(width: 800, height: 400)
      page.set_content(html(<<~'HTML'))
        <style>
          body {
            margin: 0;
            height: 3000px;
          }
          #sticky {
            position: sticky;
            top: 0;
            height: 100px;
          }
          #spacer {
            height: 430px;
          }
          #target {
            display: block;
            margin-left: 50px;
            width: 120px;
            height: 40px;
          }
        </style>
        <div id="sticky">sticky header</div>
        <div id="spacer"></div>
        <button id="target">target</button>
        <script>
          window.clicked = [];
          document.addEventListener(
            'click',
            event => {
              window.clicked.push(event.target.id);
            },
            true,
          );
        </script>
      HTML
      page.evaluate("() => window.scrollTo(0, 500)")
      expect(page.evaluate("() => document.querySelector('#target').getBoundingClientRect().top")).to eq(30)
      page.click("#target")
      expect(page.evaluate("() => window.clicked")).to eq(["target"])
    end
  end

  it "should not scroll when the element is not covered" do
    with_test_state do |page:, **|
      page.set_viewport(width: 800, height: 400)
      page.set_content(html(<<~'HTML'))
        <style>
          body {
            margin: 0;
            height: 3000px;
          }
          #target {
            position: absolute;
            top: 300px;
            left: 50px;
            width: 120px;
            height: 40px;
          }
        </style>
        <button id="target">target</button>
      HTML
      page.click("#target")
      expect(page.evaluate("() => window.scrollY")).to eq(0)
    end
  end

  it "should throw when the element is still covered after scrolling" do
    with_test_state do |page:, **|
      page.set_viewport(width: 800, height: 400)
      page.set_content(html(<<~'HTML'))
        <style>
          body {
            margin: 0;
          }
          #overlay {
            position: fixed;
            inset: 0;
          }
          #target {
            position: absolute;
            top: 200px;
            left: 50px;
            width: 120px;
            height: 40px;
          }
        </style>
        <button id="target">target</button>
        <div id="overlay"></div>
        <script>
          window.clicked = [];
          document.addEventListener(
            'click',
            event => {
              window.clicked.push(event.target.id);
            },
            true,
          );
        </script>
      HTML
      expect { page.click("#target") }.to raise_error("Node is covered by <div#overlay> at the click point")
      expect(page.evaluate("() => window.clicked")).to eq([])
    end
  end

  it "should click a checkbox that is covered by an element in its label" do
    with_test_state do |page:, **|
      page.set_content(html(<<~'HTML'))
        <style>
          label {
            position: relative;
            display: inline-block;
            width: 60px;
            height: 30px;
          }
          input {
            position: absolute;
            inset: 0;
            opacity: 0;
            margin: 0;
          }
          span {
            position: absolute;
            inset: 0;
          }
        </style>
        <label
          ><input
            id="checkbox"
            type="checkbox" /><span></span
        ></label>
      HTML
      page.click("#checkbox")
      expect(page.eval_on_selector("#checkbox", "element => element.checked")).to be(true)
    end
  end

  it "should check the click point given by the offset" do
    with_test_state do |page:, **|
      page.set_viewport(width: 800, height: 400)
      page.set_content(html(<<~'HTML'))
        <style>
          body {
            margin: 0;
            height: 3000px;
          }
          #target {
            position: absolute;
            top: 200px;
            left: 50px;
            width: 200px;
            height: 40px;
          }
          #overlay {
            position: absolute;
            top: 200px;
            left: 140px;
            width: 120px;
            height: 40px;
          }
        </style>
        <button id="target">target</button>
        <div id="overlay"></div>
        <script>
          window.clicked = [];
          document.addEventListener(
            'click',
            event => {
              window.clicked.push(event.target.id);
            },
            true,
          );
        </script>
      HTML
      handle = page.query_selector("#target")
      handle.click(offset: { x: 10, y: 10 })
      expect(page.evaluate("() => window.clicked")).to eq(["target"])
      expect { handle.click }.to raise_error("Node is covered by <div#overlay> at the click point")
    ensure
      handle&.dispose
    end
  end

  it "should click an element that has slotted content in a shadow root" do
    with_test_state do |page:, **|
      page.set_content(html(<<~'HTML'))
        <div id="host"><span id="slotted">slotted</span></div>
        <script>
          const shadowRoot = document.querySelector('#host').attachShadow({
            mode: 'open',
          });
          shadowRoot.innerHTML = '<button id="inner"><slot></slot></button>';
          window.clicked = [];
          shadowRoot.querySelector('#inner').addEventListener('click', () => {
            window.clicked.push('inner');
          });
        </script>
      HTML
      handle = page.evaluate_handle(<<~'JS')
        () => {
            return document
              .querySelector('#host')
              .shadowRoot.querySelector('#inner');
          }
      JS
      handle.as_element.click
      expect(page.evaluate('() => window.clicked')).to eq(['inner'])
    ensure
      handle&.dispose
    end
  end

  it "should click a label that is covered by its control" do
    with_test_state do |page:, **|
      page.set_content(html(<<~'HTML'))
        <style>
          label {
            position: absolute;
            top: 20px;
            left: 20px;
            width: 100px;
            height: 30px;
          }
          input {
            position: absolute;
            top: 20px;
            left: 20px;
            width: 100px;
            height: 30px;
            margin: 0;
            opacity: 0;
          }
        </style>
        <label for="checkbox">label</label>
        <input
          id="checkbox"
          type="checkbox"
        />
      HTML
      page.click("label")
      expect(page.eval_on_selector("#checkbox", "element => element.checked")).to be(true)
    end
  end

  it "should click an element in an iframe that is clipped by the parent" do
    with_test_state do |page:, **|
      page.set_viewport(width: 400, height: 300)
      page.set_content(html(<<~'HTML'))
        <style>
          body {
            margin: 0;
          }
          iframe {
            position: absolute;
            top: 0;
            left: 0;
            width: 700px;
            height: 200px;
            border: 0;
          }
        </style>
        <iframe
          srcdoc='<style>body{margin:0}button{position:absolute;left:300px;top:50px;width:350px;height:40px}</style><button id="target" onclick="window.clicked=true">target</button>'
        ></iframe>
      HTML
      frame = page.frames.fetch(1)
      frame.wait_for_selector("#target").dispose
      frame.click("#target")
      expect(frame.evaluate("() => window.clicked")).to be(true)
    end
  end

  it "should click an element that has slotted content in a closed shadow root" do
    with_test_state do |page:, **|
      page.set_content(html(<<~'HTML'))
        <div id="host"><span id="slotted">slotted</span></div>
      HTML
      handle = page.evaluate_handle(<<~'JS')
        () => {
            const host = document.querySelector('#host');
            const shadowRoot = host.attachShadow({mode: 'closed'});
            shadowRoot.innerHTML = '<button id="inner"><slot></slot></button>';
            const button = shadowRoot.querySelector('#inner');
            globalThis.clicked = [];
            button.addEventListener('click', () => {
              globalThis.clicked.push('inner');
            });
            return button;
          }
      JS
      handle.as_element.click
      expect(page.evaluate('() => window.clicked')).to eq(['inner'])
    ensure
      handle&.dispose
    end
  end

  it "should click an element in a label that is covered by the control" do
    with_test_state do |page:, **|
      page.set_content(html(<<~'HTML'))
        <style>
          label {
            position: relative;
            display: block;
            width: 100px;
            height: 30px;
          }
          input {
            position: absolute;
            inset: 0;
            margin: 0;
            opacity: 0;
            z-index: 1;
          }
          #checkmark {
            position: absolute;
            inset: 0;
          }
        </style>
        <label>
          <input
            id="checkbox"
            type="checkbox"
          />
          <span id="checkmark"></span>
        </label>
      HTML
      page.click("#checkmark")
      expect(page.eval_on_selector("#checkbox", "element => element.checked")).to be(true)
    end
  end

  it "should click a covered element when the covered check is turned off" do
    with_test_state do |page:, **|
      page.set_content(html(<<~'HTML'))
        <style>
          #overlay {
            position: absolute;
            top: 0;
            left: 0;
            width: 100%;
            height: 100%;
          }
        </style>
        <button id="target">target</button>
        <div id="overlay"></div>
      HTML
      handle = page.query_selector("#target")
      handle.click(check_coverage: false)
    ensure
      handle&.dispose
    end
  end
end
