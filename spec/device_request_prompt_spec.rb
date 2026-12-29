# frozen_string_literal: true

require "spec_helper"

RSpec.describe Puppeteer::Bidi::DeviceRequestPrompt do
  let(:transport) { RecordingTransport.new }
  let(:connection) { Puppeteer::Bidi::Connection.new(transport) }
  let(:session) { Puppeteer::Bidi::Core::Session.new(connection, { "sessionId" => "session" }) }
  let(:context) do
    user = Struct.new(:browser).new(Struct.new(:session).new(session))
    Puppeteer::Bidi::Core::BrowsingContext.new(user, nil, "page", "about:blank", nil, nil)
  end

  def send_prompt(context_id, prompt)
    params = { "context" => context_id, "prompt" => prompt, "devices" => [{ "id" => "device" }] }
    transport.receive({ "method" => "bluetooth.requestDevicePromptUpdated", "params" => params })
  end

  def reply_to_command(method, params)
    command = transport.sent.last
    expect(command[:method]).to eq(method)
    expect(command[:params]).to eq(params)
    transport.reply(command[:id], {})
  end

  it "listens before subscribing, ignores other contexts and reuses the subscription" do
    first = context.wait_for_device_prompt(1000)
    send_prompt("other", "unrelated")
    send_prompt("page", "first")
    reply_to_command("session.subscribe", events: ["bluetooth.requestDevicePromptUpdated"], contexts: ["page"])
    prompt = described_class.new(context, first.wait)
    expect(prompt.devices.first.name).to eq("UNKNOWN")
    select = Async { prompt.select(prompt.devices.first) }
    reply_to_command("bluetooth.handleRequestDevicePrompt", context: "page", prompt: "first",
                                                           accept: true, device: "device")
    select.wait

    second = context.wait_for_device_prompt(1000)
    send_prompt("page", "second")
    prompt = described_class.new(context, second.wait)
    cancel = Async { prompt.cancel }
    reply_to_command("bluetooth.handleRequestDevicePrompt", context: "page", prompt: "second", accept: false)
    cancel.wait
    expect(transport.sent.size).to eq(3)
  ensure
    connection.close
  end
end
