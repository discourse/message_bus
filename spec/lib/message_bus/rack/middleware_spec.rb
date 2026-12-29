# frozen_string_literal: true
# coding: utf-8

require_relative '../../../spec_helper'
require 'message_bus'
require 'rack/test'

describe MessageBus::Rack::Middleware do
  include Rack::Test::Methods
  let(:extra_middleware) { nil }
  let(:base_route) { nil }

  before do
    bus = @bus = MessageBus::Instance.new
    @bus.configure(test_config_for_backend(CURRENT_BACKEND))
    @bus.long_polling_enabled = false
    @bus.base_route = base_route if base_route

    e_m = extra_middleware
    builder = Rack::Builder.new {
      use FakeAsyncMiddleware, message_bus: bus
      use e_m if e_m
      use MessageBus::Rack::Middleware, message_bus: bus
      run lambda { |_env| [500, { 'content-type' => 'text/html' }, 'should not be called'] }
    }

    @async_middleware = builder.to_app
    @message_bus_middleware = @async_middleware.app
  end

  after do
    @message_bus_middleware.stop_listener
    @bus.reset!
    @bus.destroy
  end

  def app
    @async_middleware
  end

  module LongPolling
    extend Minitest::Spec::DSL

    before do
      @bus.long_polling_enabled = true
    end

    describe "with altered base_route" do
      let(:base_route) { "/base/route/" }

      it "should respond as normal" do
        post "/base/route/message-bus/ABC?dlp=t", '/foo1' => 0
        @async_middleware.in_async?.must_equal false
        last_response.ok?.must_equal true
      end
    end

    it "should respond right away if dlp=t" do
      post "/message-bus/ABC?dlp=t", '/foo1' => 0
      @async_middleware.in_async?.must_equal false
      last_response.ok?.must_equal true
    end

    it "should respond with a 404 if the client_id is missing" do
      post "/message-bus/?dlp=t", '/foo1' => 0
      last_response.not_found?.must_equal true
    end

    it "should respond right away to long polls that are polling on -1 with the last_id" do
      post "/message-bus/ABC", '/foo' => -1
      last_response.ok?.must_equal true
      parsed = JSON.parse(last_response.body)
      parsed.length.must_equal 1
      parsed[0]["channel"].must_equal "/__status"
      parsed[0]["data"]["/foo"].must_equal @bus.last_id("/foo")
    end

    it "should respond to long polls when data is available" do
      middleware = @async_middleware
      bus = @bus

      @bus.extra_response_headers_lookup do |_env|
        { "FOO" => "BAR" }
      end

      t = Thread.new do
        wait_for(2000) { middleware.in_async? }
        bus.publish "/foo", "םוֹלשָׁ"
      end

      post "/message-bus/ABC", '/foo' => nil

      last_response.ok?.must_equal true
      parsed = JSON.parse(last_response.body)
      parsed.length.must_equal 1
      parsed[0]["data"].must_equal "םוֹלשָׁ"

      last_response.headers["FOO"].must_equal "BAR"
      t.join
    end

    it "should timeout within its allotted slot" do
      begin
        @bus.long_polling_interval = 10
        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        post "/message-bus/ABC", '/foo' => nil
        elapsed_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000
        # Leave enough headroom for scheduler jitter on busy CI runners.
        elapsed_ms.must_be :<, 250
      ensure
        @bus.long_polling_interval = 5000
      end
    end
  end

  describe "thin async" do
    before do
      @async_middleware.simulate_thin_async
    end

    include LongPolling
  end

  describe "hijack" do
    before do
      @async_middleware.simulate_hijack
      @bus.rack_hijack_enabled = true
    end

    include LongPolling
  end

  describe "start listener" do
    let(:app) { ->(_) { [200, {}, []] } }

    it "never subscribes" do
      bus = MessageBus::Instance.new
      bus.off

      middleware = MessageBus::Rack::Middleware.new(app, message_bus: bus)

      middleware.started_listener.must_equal false
    end
  end

  describe "polling" do
    before do
      @bus.long_polling_enabled = false
    end

    it "should include access control headers" do
      @bus.extra_response_headers_lookup do |_env|
        { "FOO" => "BAR" }
      end

      client_id = "ABCD"

      # client always keeps a list of channels with last message id they got on each
      post "/message-bus/#{client_id}",
           '/foo' => nil,
           '/bar' => nil

      last_response.headers["FOO"].must_equal "BAR"
    end

    it "should respond with a 200 to a subscribe" do
      client_id = "ABCD"

      # client always keeps a list of channels with last message id they got on each
      post "/message-bus/#{client_id}",
           '/foo' => nil,
           '/bar' => nil

      last_response.ok?.must_equal true
    end

    # this means we recover from redis reset
    it "should understand that larger than position is the same as -1" do
      @bus.publish('/foo', 'bar')
      @bus.publish('/baz', 'test')
      @bus.publish('/boom', 'bang')

      post "/message-bus/ABCD",
           '/foo' => 1_000_000,
           '/baz' => @bus.last_id('/baz') + 1,
           '/boom' => 1_000_000

      last_response.ok?.must_equal true
      parsed = JSON.parse(last_response.body)

      parsed.length.must_equal 1
      parsed[0]["channel"].must_equal "/__status"
      parsed[0]["data"]["/foo"].must_equal @bus.last_id("/foo")
      parsed[0]["data"]["/boom"].must_equal @bus.last_id("/boom")
    end

    it "should correctly understand that -1 means stuff from now onwards" do
      # even if allow chunked
      @bus.chunked_encoding_enabled = true

      @bus.publish('/foo', 'bar')
      @bus.publish('/baz', 'test')
      @bus.publish('/boom', 'bang')

      post "/message-bus/ABCD",
           '/foo' => -1,
           '/baz' => @bus.last_id('/baz') + 1,
           '/boom' => -1

      last_response.ok?.must_equal true
      parsed = JSON.parse(last_response.body)

      parsed.length.must_equal 1
      parsed[0]["channel"].must_equal "/__status"
      parsed[0]["data"]["/foo"].must_equal @bus.last_id("/foo")
      parsed[0]["data"]["/boom"].must_equal @bus.last_id("/boom")
    end

    it "should respond with the data if messages exist in the backlog" do
      id = @bus.last_id('/foo')

      @bus.publish("/foo", "barbs")
      @bus.publish("/foo", "borbs")

      client_id = "ABCD"
      post "/message-bus/#{client_id}",
           '/foo' => id,
           '/bar' => nil

      parsed = JSON.parse(last_response.body)
      parsed.length.must_equal 2
      parsed[0]["data"].must_equal "barbs"
      parsed[1]["data"].must_equal "borbs"
    end

    it "should use the correct client ID" do
      id = @bus.last_id('/foo')

      client_id = "aBc123"
      @bus.publish("/foo", "msg1", client_ids: [client_id])
      @bus.publish("/foo", "msg2", client_ids: ["not_me#{client_id}"])

      post "/message-bus/#{client_id}",
           '/foo' => id

      parsed = JSON.parse(last_response.body)
      parsed.length.must_equal 2
      parsed[0]["data"].must_equal("msg1")
      parsed[1]["data"].wont_equal("msg2")
    end

    it "should use the correct client ID with additional path" do
      id = @bus.last_id('/foo')

      client_id = "aBc123"
      @bus.publish("/foo", "msg1", client_ids: [client_id])
      @bus.publish("/foo", "msg2", client_ids: ["not_me#{client_id}"])

      post "/message-bus/#{client_id}/path/not/needed",
           '/foo' => id

      parsed = JSON.parse(last_response.body)
      parsed.length.must_equal 2
      parsed[0]["data"].must_equal("msg1")
      parsed[1]["data"].wont_equal("msg2")
    end

    it "should have no cross talk" do
      seq = 0
      @bus.site_id_lookup do
        (seq += 1).to_s
      end

      # published on channel 1
      msg = @bus.publish("/foo", "test")

      # subscribed on channel 2
      post "/message-bus/ABCD",
           '/foo' => (msg - 1)

      parsed = JSON.parse(last_response.body)
      parsed.length.must_equal 0
    end

    it "should have global cross talk" do
      seq = 0
      @bus.site_id_lookup do
        (seq += 1).to_s
      end

      msg = @bus.publish("/global/foo", "test")

      post "/message-bus/ABCD",
           '/global/foo' => (msg - 1)

      parsed = JSON.parse(last_response.body)
      parsed.length.must_equal 1
    end

    it "should not get consumed messages" do
      @bus.publish("/foo", "barbs")
      id = @bus.last_id('/foo')

      client_id = "ABCD"
      post "/message-bus/#{client_id}",
           '/foo' => id

      parsed = JSON.parse(last_response.body)
      parsed.length.must_equal 0
    end

    it "should filter by user correctly" do
      id = @bus.publish("/foo", "test", user_ids: [1])
      @bus.user_id_lookup do |_env|
        0
      end

      client_id = "ABCD"
      post "/message-bus/#{client_id}",
           '/foo' => id - 1

      parsed = JSON.parse(last_response.body)
      parsed.length.must_equal 1

      message = parsed.first

      message["channel"].must_equal "/__status"
      message["data"].must_equal("/foo" => 1)

      @bus.user_id_lookup do |_env|
        1
      end

      post "/message-bus/#{client_id}",
           '/foo' => id - 1

      parsed = JSON.parse(last_response.body)
      parsed.length.must_equal 1
    end

    it "should filter by group correctly" do
      id = @bus.publish("/foo", "test", group_ids: [3, 4, 5])
      @bus.group_ids_lookup do |_env|
        [0, 1, 2]
      end

      client_id = "ABCD"
      post "/message-bus/#{client_id}",
           '/foo' => id - 1

      parsed = JSON.parse(last_response.body)
      message = parsed.first

      message["channel"].must_equal "/__status"
      message["data"].must_equal("/foo" => 1)

      @bus.group_ids_lookup do |_env|
        [1, 7, 4, 100]
      end

      post "/message-bus/#{client_id}",
           '/foo' => id - 1

      parsed = JSON.parse(last_response.body)
      parsed.length.must_equal 1
    end

    it "can decode a JSON encoded request" do
      id = @bus.last_id('/foo')
      @bus.publish("/foo", json: true)
      post("/message-bus/1234",
           JSON.generate('/foo' => id),
           "CONTENT_TYPE" => "application/json")
      JSON.parse(last_response.body).first["data"].must_equal('json' => true)
    end

    describe "poll limits" do
      let(:json) { JSON.generate("/foo" => -1, "/bar" => -1, "__seq" => 1) }
      let(:form) { "/foo=-1&/bar=-1&__seq=1" }

      def post_json(body, env = {})
        post("/message-bus/1234", body, { "CONTENT_TYPE" => "application/json" }.merge(env))
      end

      def post_form(body, env = {})
        post("/message-bus/1234", body, env)
      end

      def polled_channels
        JSON.parse(last_response.body).first["data"].keys
      end

      it "accepts a JSON poll at both limits" do
        @bus.max_poll_entries = 3
        @bus.max_poll_body_bytes = json.bytesize

        post_json(json)

        polled_channels.must_equal ["/foo", "/bar"]
      end

      it "accepts a form poll at both limits" do
        @bus.max_poll_entries = 3
        @bus.max_poll_body_bytes = form.bytesize

        post_form(form)

        polled_channels.must_equal ["/foo", "/bar"]
      end

      it "rejects polls with too many entries" do
        @bus.max_poll_entries = 2

        post_json(json)
        last_response.status.must_equal 400

        post_form(form)
        last_response.status.must_equal 400
      end

      it "rejects a form poll with more entries than Rack parses" do
        post_form((1..5000).map { |i| "/#{i}=" }.join("&"))
        last_response.status.must_equal 400
      end

      it "rejects polls with a body that is too large" do
        @bus.max_poll_body_bytes = form.bytesize - 1

        post_json(json)
        last_response.status.must_equal 400

        post_form(form)
        last_response.status.must_equal 400
      end

      it "stops reading a body of undeclared length at the limit" do
        @bus.max_poll_body_bytes = 10
        input = StringIO.new("/foo=" + "1" * 100)

        post_form(nil, "CONTENT_LENGTH" => nil, "rack.input" => input)

        last_response.status.must_equal 400
        input.pos.must_equal 11
      end

      it "rejects JSON that is not an object" do
        post_json(JSON.generate(["/foo", "/foo"]))
        last_response.status.must_equal 400
      end

      it "accepts a JSON body that arrives in several reads" do
        input = Struct.new(:io) do
          def read(length, buffer = +"")
            io.read([length, 5].min, buffer)
          end

          def rewind
            io.rewind
          end
        end
        body = JSON.generate("/föö" => -1)

        post_json(nil, "CONTENT_LENGTH" => nil, "rack.input" => input.new(StringIO.new(body)))

        polled_channels.must_equal ["/föö"]
      end

      it "accepts JSON with non ASCII channels when the default encoding is not UTF-8" do
        default_external = Encoding.default_external
        Encoding.default_external = Encoding::US_ASCII

        post_json(JSON.generate("/föö" => -1))

        polled_channels.must_equal ["/föö"]
      ensure
        Encoding.default_external = default_external
      end

      it "labels the rejection as plain text" do
        @bus.max_poll_entries = 0
        post_form(form)
        last_response.headers["content-type"].must_equal "text/plain"
      end

      it "leaves the parsed form available to outer middleware" do
        post_form(form)
        Rack::Request.new(last_request.env).POST.must_equal("/foo" => "-1", "/bar" => "-1", "__seq" => "1")
      end

      it "leaves uploaded files available for cleanup by outer middleware" do
        @bus.max_poll_entries = 0
        file = Rack::Test::UploadedFile.new(StringIO.new("data"), "text/plain", original_filename: "file")

        post("/message-bus/1234", "/foo" => file)

        last_request.env["rack.tempfiles"].length.must_equal 1
      end

      describe "when an earlier middleware has read the body" do
        let(:extra_middleware) do
          Struct.new(:app) do
            def call(env)
              env["rack.input"].read
              app.call(env)
            end
          end
        end

        it "accepts the poll on Rack 2" do
          @message_bus_middleware = @async_middleware.app.app
          skip "Rack 3 does not require a rewindable body" unless Rack.release.start_with?("2.")

          post_form(form)

          polled_channels.must_equal ["/foo", "/bar"]
        end
      end

      describe "when an earlier middleware has parsed the form and replaced the body" do
        let(:extra_middleware) do
          Struct.new(:app) do
            def call(env)
              Rack::Request.new(env).POST
              env["rack.input"] = StringIO.new("/new=-1")
              env["CONTENT_LENGTH"] = "7"
              app.call(env)
            end
          end
        end

        it "uses the new body before Rack 3.2" do
          @message_bus_middleware = @async_middleware.app.app
          skip "Rack 3.2 keeps the first form" if Gem::Version.new(Rack.release) >= Gem::Version.new("3.2")

          @bus.max_poll_body_bytes = 7

          post_form("/original=-1")

          polled_channels.must_equal ["/new"]
        end
      end

      describe "when an earlier middleware has parsed the form" do
        let(:extra_middleware) do
          Struct.new(:app) do
            def call(env)
              Rack::Request.new(env).POST
              app.call(env)
            end
          end
        end

        before { @message_bus_middleware = @async_middleware.app.app }

        it "accepts the poll" do
          post_form(form)

          polled_channels.must_equal ["/foo", "/bar"]
        end

        it "rejects a multipart poll with a body that is too large" do
          body = "--b\r\ncontent-disposition: form-data; name=\"/foo\"\r\n\r\n-1\r\n--b--\r\n"
          @bus.max_poll_body_bytes = body.bytesize - 1

          post("/message-bus/1234", body, "CONTENT_TYPE" => "multipart/form-data; boundary=b")

          last_response.status.must_equal 400
        end

        it "rejects a poll with a body that is too large when its length is not declared" do
          @bus.max_poll_body_bytes = form.bytesize - 1

          post_form(nil, "CONTENT_LENGTH" => nil, "rack.input" => StringIO.new(form))

          last_response.status.must_equal 400
        end
      end
    end

    it "should tell Rack to skip committing the session" do
      post "/message-bus/1234", {}, { "rack.session.options" => {} }
      last_request.env["rack.session.options"][:skip].must_equal true
    end

    describe "on_middleware_error handling" do
      it "allows error handling of middleware failures" do
        @bus.on_middleware_error do |_env, err|
          if ArgumentError === err
            [407, {}, []]
          end
        end

        @bus.group_ids_lookup do |_env|
          raise ArgumentError
        end

        post("/message-bus/1234",
             JSON.generate('/foo' => 1),
             "CONTENT_TYPE" => "application/json")

        last_response.status.must_equal 407
      end

      it "does not handle exceptions from downstream middleware" do
        @bus.on_middleware_error do |_env, err|
          [404, {}, []]
        end

        get("/")

        last_response.status.must_equal 500
        last_response.body.must_equal 'should not be called'
      end
    end

    describe "messagebus.channels env support" do
      let(:extra_middleware) do
        Class.new do
          attr_reader :app

          def initialize(app)
            @app = app
          end

          def call(env)
            @app.call(env.merge('message_bus.channels' => { '/foo' => 0 }))
          end
        end
      end

      it "should respect messagebus.channels in the environment to force channels" do
        @message_bus_middleware = @async_middleware.app.app
        foo_id = @bus.publish("/foo", "testfoo")
        bar_id = @bus.publish("/bar", "testbar")

        post "/message-bus/ABCD",
             '/foo' => foo_id - 1

        parsed = JSON.parse(last_response.body)
        parsed.first['data'].must_equal 'testfoo'

        post "/message-bus/ABCD",
             '/bar' => bar_id - 1

        parsed = JSON.parse(last_response.body)
        parsed.first['data'].must_equal 'testfoo'
      end

      it "does not apply the poll limits to channels from the environment" do
        @message_bus_middleware = @async_middleware.app.app
        @bus.max_poll_entries = 0
        @bus.max_poll_body_bytes = 0
        @bus.publish("/foo", "testfoo")

        post "/message-bus/ABCD", '/bar' => 0

        JSON.parse(last_response.body).first['data'].must_equal 'testfoo'
      end
    end
  end
end
