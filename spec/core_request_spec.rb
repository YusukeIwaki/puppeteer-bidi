# frozen_string_literal: true

require "spec_helper"

RSpec.describe Puppeteer::Bidi::Core::Request do
  let(:session) { Puppeteer::Bidi::Core::EventEmitter.new }
  let(:context) do
    browser = Struct.new(:session).new(session)
    user = Struct.new(:browser).new(browser)
    Class.new(Puppeteer::Bidi::Core::EventEmitter) do
      attr_accessor :id, :user_context
    end.new.tap do |context|
      context.id = "page"
      context.user_context = user
    end
  end
  let(:event) do
    { "context" => "page", "redirectCount" => 0, "isBlocked" => true,
      "request" => { "request" => "id", "url" => "https://example.com/", "headers" => [] } }
  end
  let!(:request) { described_class.from(context, event) }

  def complete(status, header = nil)
    headers = header ? [{ "name" => header, "value" => { "type" => "string", "value" => "/" } }] : []
    response = { "status" => status, "headers" => headers }
    session.emit("network.responseCompleted", event.merge("response" => response, "isBlocked" => false))
    expect(request.response).to eq(response)
  end

  [200, 300, 304, 404].each do |status|
    it "disposes #{status} even with Location and ignores later events" do
      complete(status, "Location")
      expect(request).to be_disposed
      session.emit("network.fetchError", event.merge("errorText" => "late"))
      expect(request.error).to be_nil
    end
  end

  [301, 302, 303, 307, 308].each do |status|
    it "disposes #{status} without Location" do
      complete(status)
      expect(request).to be_disposed
    end

    it "keeps #{status} with Location alive until the next request starts" do
      redirected = nil
      request.on(:redirect) { |next_request| redirected = next_request }
      complete(status, "Location")
      expect(request).not_to be_disposed
      session.emit("network.beforeRequestSent", event.merge("redirectCount" => 1))
      expect(request).to be_disposed
      expect(redirected).to be_a(described_class)
      expect(redirected).not_to be_disposed
    end
  end

  it "matches Location case-insensitively" do
    complete(302, "location")
    expect(request).not_to be_disposed
  end

  it "updates blocking state across authentication, response start and completion" do
    expect(request).to be_blocked
    session.emit("network.authRequired", event.merge("isBlocked" => false, "response" => { "status" => 401 }))
    expect(request).not_to be_blocked
    session.emit("network.responseStarted", event.merge("isBlocked" => true, "response" => { "status" => 200 }))
    expect(request).to be_blocked
    complete(200)
    expect(request).not_to be_blocked
  end

  it "keeps each action's highest priority payload and breaks ties in favor of abort" do
    http = Puppeteer::Bidi::HTTPRequest.new(request, nil, true, nil)
    http.continue({ headers: { "X-Test" => ["a", "b"] } }, 2)
    http.respond({ status: 201 }, 2)
    http.abort("aborted", 2)
    http.continue({ method: "POST" }, 1)
    http.respond({ status: 204 }, 1)
    http.abort("failed", 1)
    expect(http.intercept_resolution_state).to eq(action: "abort", priority: 2)
    expect(http.continue_request_overrides).to eq(headers: { "X-Test" => "a, b" })
    expect(http.response_for_request).to eq(status: 201)
    expect(http.abort_error_reason).to eq("Aborted")
  end

  it "rejects line breaks before changing the interception state" do
    http = Puppeteer::Bidi::HTTPRequest.new(request, nil, true, nil)
    [{ "X\rTest" => "a" }, { "X-Test" => ["a", "b\nc"] }].each do |headers|
      expect { http.continue({ headers: headers }, 1) }.to raise_error(Puppeteer::Bidi::Error, /CRLF/)
      expect(http.continue_request_overrides).to be_empty
    end
  end
end
