# frozen_string_literal: true

require_relative '../spec_helper'
require 'message_bus'

describe MessageBus do
  before do
    @bus = MessageBus::Instance.new
    @bus.site_id_lookup do
      "magic"
    end
    @bus.configure(test_config_for_backend(CURRENT_BACKEND))
    @bus.define_audience(:user) { |_env| nil }
    @bus.define_audience(:group) { |_env| nil }
  end

  after do
    @bus.reset!
    @bus.destroy
  end

  it "destroying immediately after `after_fork` does not lock" do
    10.times do
      @bus.on
      @bus.after_fork
      @bus.destroy
    end
  end

  describe "#base_route=" do
    it "adds leading and trailing slashes" do
      @bus.base_route = "my/base/route"
      @bus.base_route.must_equal '/my/base/route/'
    end

    it "leaves existing leading and trailing slashes" do
      @bus.base_route = "/my/base/route/"
      @bus.base_route.must_equal '/my/base/route/'
    end

    it "removes duplicate slashes" do
      @bus.base_route = "//my///base/route"
      @bus.base_route.must_equal '/my/base/route/'
    end
  end

  it "can subscribe from a point in time" do
    @bus.publish("/minion", "banana", to: :everyone)

    data1 = []
    data2 = []
    data3 = []

    @bus.subscribe("/minion") do |msg|
      data1 << msg.data
    end

    @bus.subscribe("/minion", 0) do |msg|
      data2 << msg.data
    end

    @bus.subscribe("/minion", 1) do |msg|
      data3 << msg.data
    end

    @bus.publish("/minion", "bananana", to: :everyone)
    @bus.publish("/minion", "it's so fluffy", to: :everyone)

    wait_for(2000) do
      data3.length == 3 && data2.length == 3 && data1.length == 2
    end

    data1.must_equal ['bananana', "it's so fluffy"]
    data2.must_equal ['banana', 'bananana', "it's so fluffy"]
    data3.must_equal ['banana', 'bananana', "it's so fluffy"]
  end

  it "should recover from a reset" do
    data = nil
    @bus.subscribe("/chuck") do |msg|
      data = msg.data
    end
    @bus.publish("/chuck", { norris: true }, to: :everyone)
    @bus.publish("/chuck", { norris: true }, to: :everyone)
    @bus.publish("/chuck", { norris: true }, to: :everyone)

    @bus.backend_instance.reset!

    @bus.publish("/chuck", { yeager: true }, to: :everyone)

    wait_for(2000) { data && data["yeager"] }

    data["yeager"].must_equal true
  end

  it "should recover from a backlog expiring" do
    data = nil
    @bus.subscribe("/chuck") do |msg|
      data = msg.data
    end
    @bus.publish("/chuck", { norris: true }, to: :everyone)
    @bus.publish("/chuck", { norris: true }, to: :everyone)
    @bus.publish("/chuck", { norris: true }, to: :everyone)

    @bus.backend_instance.expire_all_backlogs!

    @bus.publish("/chuck", { yeager: true }, to: :everyone)

    wait_for(2000) { data && data["yeager"] }

    data["yeager"].must_equal true
  end

  it "should automatically decode hashed messages" do
    data = nil
    @bus.subscribe("/chuck") do |msg|
      data = msg.data
    end
    @bus.publish("/chuck", { norris: true }, to: :everyone)
    wait_for(2000) { data }

    data["norris"].must_equal true
  end

  it "should get a message if it subscribes to it" do
    audience, data, site_id, channel = nil

    @bus.subscribe("/chuck") do |msg|
      data = msg.data
      site_id = msg.site_id
      channel = msg.channel
      audience = msg.audience
    end

    @bus.publish("/chuck", "norris", to: MessageBus.audience(:user, any_of: [1, 2, 3]))

    wait_for(2000) { data }

    data.must_equal 'norris'
    site_id.must_equal 'magic'
    channel.must_equal '/chuck'
    audience.include?(user: 3).must_equal true
    audience.include?(user: 4).must_equal false
  end

  it "should get global messages if it subscribes to them" do
    data, site_id, channel = nil

    @bus.subscribe do |msg|
      data = msg.data
      site_id = msg.site_id
      channel = msg.channel
    end

    @bus.publish("/chuck", "norris", to: :everyone)

    wait_for(2000) { data }

    data.must_equal 'norris'
    site_id.must_equal 'magic'
    channel.must_equal '/chuck'
  end

  it "should have the ability to grab the backlog messages in the correct order" do
    id = @bus.publish("/chuck", "norris", to: :everyone)
    @bus.publish("/chuck", "foo", to: :everyone)
    @bus.publish("/chuck", "bar", to: :everyone)

    r = @bus.backlog("/chuck", id)

    r.map { |i| i.data }.to_a.must_equal ['foo', 'bar']
  end

  it "should correctly get full backlog of a channel" do
    @bus.publish("/chuck", "norris", to: :everyone)
    @bus.publish("/chuck", "foo", to: :everyone)
    @bus.publish("/chuckles", "bar", to: :everyone)

    @bus.backlog("/chuck").map { |i| i.data }.to_a.must_equal ['norris', 'foo']
  end

  it "should correctly restrict the backlog size of a channel" do
    @bus.publish("/chuck", "norris", to: :everyone)
    @bus.publish("/chuck", "foo", max_backlog_size: 1, to: :everyone)

    @bus.backlog("/chuck").map { |i| i.data }.to_a.must_equal ['foo']
  end

  it "can be turned off" do
    @bus.off

    @bus.off?.must_equal true

    @bus.publish("/chuck", "norris", to: :everyone)

    @bus.backlog("/chuck").to_a.must_equal []
  end

  it "can be turned off only for subscriptions" do
    @bus.off(disable_publish: false)

    @bus.off?.must_equal true

    data = []

    @bus.subscribe("/chuck") do |msg|
      data << msg.data
    end

    @bus.publish("/chuck", "norris", to: :everyone)

    @bus.on

    @bus.subscribe("/chuck") do |msg|
      data << msg.data
    end

    @bus.publish("/chuck", "berry", to: :everyone)

    wait_for(2000) { data.length > 0 }

    data.must_equal ["berry"]

    @bus.backlog("/chuck").map(&:data).to_a.must_equal ["norris", "berry"]
  end

  it "can call destroy multiple times" do
    @bus.destroy
    @bus.destroy
    @bus.destroy
  end

  it "can be turned on after destroy" do
    @bus.destroy

    @bus.on

    @bus.after_fork
  end

  it "allows you to look up last_message" do
    @bus.publish("/bob", "dylan", to: :everyone)
    @bus.publish("/bob", "marley", to: :everyone)
    @bus.last_message("/bob").data.must_equal "marley"
    assert_nil @bus.last_message("/nothing")
  end

  describe "#publish" do
    it "allows publishing to a explicit site" do
      data, site_id, channel = nil

      @bus.subscribe do |msg|
        data = msg.data
        site_id = msg.site_id
        channel = msg.channel
      end

      @bus.publish("/chuck", "norris", site_id: "law-and-order", to: :everyone)

      wait_for(2000) { data }

      data.must_equal 'norris'
      site_id.must_equal 'law-and-order'
      channel.must_equal '/chuck'
    end
  end

  describe "global subscriptions" do
    before do
      seq = 0
      @bus.site_id_lookup do
        (seq += 1).to_s
      end
    end

    it "can get last_message" do
      @bus.publish("/global/test", "test", to: :everyone)
      @bus.last_message("/global/test").data.must_equal "test"
    end

    it "can subscribe globally" do
      data = nil
      @bus.subscribe do |message|
        data = message.data
      end

      @bus.publish("/global/test", "test", to: :everyone)
      wait_for(1000) { data }

      data.must_equal "test"
    end

    it "can subscribe to channel" do
      data = nil
      @bus.subscribe("/global/test") do |message|
        data = message.data
      end

      @bus.publish("/global/test", "test", to: :everyone)
      wait_for(1000) { data }

      data.must_equal "test"
    end

    it "rejects a restricted audience" do
      assert_raises(MessageBus::InvalidMessage) do
        @bus.publish("/global/test", "test", to: MessageBus.audience(:user, 1))
      end
    end

    it "accepts client IDs, which are not specific to a site" do
      @bus.publish("/global/test", "test", to: MessageBus.audience(:client, "abc"))

      @bus.last_message("/global/test").audience.must_equal MessageBus.audience(:client, "abc")
    end
  end

  describe "publishing to an audience" do
    let(:readers) { MessageBus.audience(:user, 7) }
    let(:moderator_readers) do
      readers.and(:group, 2)
    end

    def client(**audience_ids)
      MessageBus::Client.new(client_id: "abc", audience_ids:, message_bus: @bus)
    end

    it "delivers only to the clients it includes" do
      @bus.publish("/chuck", "norris", to: moderator_readers)
      message = @bus.backlog("/chuck").first

      client(user: 7, group: [2]).allowed?(message).must_equal true
      client(user: 7, group: [3]).allowed?(message).must_equal false
      client(user: 8, group: [2]).allowed?(message).must_equal false
    end

    it "requires an audience" do
      assert_raises(ArgumentError) { @bus.publish("/chuck", "norris") }
      assert_raises(ArgumentError) { @bus.publish("/chuck", status: "norris", group_ids: [2]) }
      assert_raises(ArgumentError) { @bus.publish("/chuck", "norris", user_ids: [7]) }
      assert_raises(ArgumentError) { @bus.publish("/chuck", "norris", to: nil) }
      assert_raises(ArgumentError) { @bus.publish("/chuck", "norris", to: { user: 7 }) }
    end

    it "rejects an audience that the application has not defined" do
      error = assert_raises(ArgumentError) do
        @bus.publish("/chuck", "norris", to: readers.or(:gruop, 2))
      end

      error.message.must_equal "unknown audience :gruop, define_audience has :user, :group"
    end

    it "rejects a second or built in definition of an audience" do
      %i[user client everyone server_only].each do |type|
        assert_raises(ArgumentError) { @bus.define_audience(type) { nil } }
      end
    end

    it "rejects a definition that could not be used" do
      assert_raises(ArgumentError) { @bus.define_audience("team") { nil } }
      assert_raises(ArgumentError) { @bus.define_audience(:team) }
    end

    it "delivers messages for the server only to subscribers and not to clients" do
      data = nil
      @bus.subscribe("/chuck") { |message| data = message.data }
      @bus.publish("/chuck", "norris", to: :server_only)
      wait_for(2000) { data }

      data.must_equal "norris"
      client(user: 7, group: [2]).allowed?(@bus.backlog("/chuck").first).must_equal false
    end

    it "delivers messages from older versions to nobody" do
      @bus.backend_instance.publish(
        @bus.send(:encode_channel_name, "/chuck"),
        @bus.transport_codec.encode({ "data" => "norris", "user_ids" => [7] })
      )

      client(user: 7).allowed?(@bus.backlog("/chuck").first).must_equal false
    end

    it "stores messages so that older versions deliver them to nobody" do
      @bus.publish("/chuck", "norris", to: MessageBus.audience(:user, 7))
      encoded = @bus.backend_instance.backlog(@bus.send(:encode_channel_name, "/chuck")).first

      @bus.transport_codec.decode(encoded.data)["group_ids"].must_equal [{}]
    end
  end

  it "should support forking properly" do
    test_never :memory

    data = []
    @bus.subscribe do |msg|
      data << msg.data
    end

    @bus.publish("/hello", "pre-fork", to: :everyone)
    wait_for(2000) { data.length == 1 }

    if child = Process.fork
      # The child was forked and we received its PID

      # Wait for fork to finish so we're asserting that we can still publish after it has
      Process.wait(child)

      @bus.publish("/hello", "continuation", to: :everyone)
    else
      begin
        @bus.after_fork
        GC.start
        @bus.publish("/hello", "from-fork", to: :everyone)
      ensure
        exit!(0)
      end
    end

    wait_for(2000) { data.length == 3 }

    @bus.publish("/hello", "after-fork", to: :everyone)

    wait_for(2000) { data.length == 4 }

    data.must_equal(["pre-fork", "from-fork", "continuation", "after-fork"])
  end

  describe '#register_client_message_filter' do
    it 'should register the message filter correctly' do
      @bus.register_client_message_filter('/test')

      @bus.client_message_filters.must_equal([])

      @bus.register_client_message_filter('/test') { puts "hello world" }

      channel, blk = @bus.client_message_filters[0]

      blk.must_respond_to(:call)
      channel.must_equal('/test')
    end
  end

  describe "keepalive reconnect watchdog" do
    def fast_keepalive
      0.5
    end

    before do
      @original_min_keepalive = MessageBus::Implementation::MIN_KEEPALIVE
      MessageBus::Implementation.send(:remove_const, :MIN_KEEPALIVE)
      MessageBus::Implementation.const_set(:MIN_KEEPALIVE, 0)

      @log_output = StringIO.new
      @bus.configure(keepalive_interval: fast_keepalive, logger: Logger.new(@log_output))
    end

    after do
      MessageBus::Implementation.send(:remove_const, :MIN_KEEPALIVE)
      MessageBus::Implementation.const_set(:MIN_KEEPALIVE, @original_min_keepalive)
    end

    def stall_global_subscribe(backend)
      backend.define_singleton_method(:global_subscribe) do |_last_id = nil, &_blk|
        @subscribed = true
        sleep(0.001) while @subscribed
      end
    end

    it "invokes request_reconnect and logs a warning when subscriber reads stall" do
      backend = @bus.backend_instance
      reconnect_calls = 0
      stall_global_subscribe(backend)

      backend.define_singleton_method(:request_reconnect) do
        reconnect_calls += 1
        @subscribed = false
      end

      @bus.after_fork
      wait_for(1000) { @bus.listening? }

      wait_for(4000) { reconnect_calls == 1 }
      wait_for(4000) { @log_output.string.include?("no longer functioning correctly") }

      reconnect_calls.must_equal 1
      @log_output.string.must_include "timed out"
      @log_output.string.must_include "no longer functioning correctly"
    end

    it "resets @last_message so reconnect attempts are not immediate cascades" do
      backend = @bus.backend_instance
      reconnect_times = []
      stall_global_subscribe(backend)

      backend.define_singleton_method(:request_reconnect) do
        reconnect_times << Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      @bus.after_fork
      wait_for(1000) { @bus.listening? }
      wait_for(7000) { reconnect_times.length >= 2 }

      first_gap = reconnect_times[1] - reconnect_times[0]
      first_gap.must_be :>=, fast_keepalive * 2.8
    end

    it "stays armed and tries again when request_reconnect raises" do
      backend = @bus.backend_instance
      reconnect_calls = 0
      stall_global_subscribe(backend)

      backend.define_singleton_method(:request_reconnect) do
        reconnect_calls += 1
        raise IOError, "simulated connection error"
      end

      @bus.after_fork
      wait_for(1000) { @bus.listening? }

      wait_for(8000) { reconnect_calls >= 2 }

      reconnect_calls.must_be :>=, 2
      @log_output.string.must_include "Failed to request subscriber reconnect"
      @log_output.string.must_include "simulated connection error"
    end

    it "stays armed when the keepalive publish raises" do
      backend = @bus.backend_instance
      publish_calls = 0
      real_publish = backend.method(:publish)
      stall_global_subscribe(backend)

      backend.define_singleton_method(:publish) do |*args, &blk|
        publish_calls += 1
        raise IOError, "simulated publish failure" if publish_calls == 1

        real_publish.call(*args, &blk)
      end

      @bus.after_fork
      wait_for(1000) { @bus.listening? }
      wait_for(5000) { publish_calls >= 3 }

      publish_calls.must_be :>=, 3
      @log_output.string.must_include "simulated publish failure"
    end
  end
end
