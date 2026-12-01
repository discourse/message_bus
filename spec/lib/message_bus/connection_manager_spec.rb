# frozen_string_literal: true

require_relative '../../spec_helper'
require 'message_bus'

class FakeAsync
  attr_accessor :cleanup_timer

  def initialize
    @sent = nil
  end

  def <<(val)
    sleep 0.01 # simulate IO
    @sent ||= +""
    @sent << val
  end

  def sent
    @sent
  end

  def done
    @done = true
  end

  def done?
    @done
  end
end

class FakeTimer
  attr_accessor :cancelled
  def cancel
    @cancelled = true
  end
end

describe MessageBus::ConnectionManager do
  before do
    @bus = MessageBus
    @manager = MessageBus::ConnectionManager.new(@bus)
    @client = MessageBus::Client.new(client_id: "xyz", user_id: 1, site_id: 10)
    @resp = FakeAsync.new
    @client.async_response = @resp
    @client.subscribe('test', -1)
    @manager.add_client(@client)
    @client.cleanup_timer = FakeTimer.new
  end

  it "should cancel the timer after its responds" do
    m = MessageBus::Message.new(1, 1, "test", "data")
    m.site_id = 10
    @manager.notify_clients(m)
    @client.cleanup_timer.cancelled.must_equal true
  end

  it "does not remove a client that replaced the one being removed" do
    replaced = @client
    current = MessageBus::Client.new(client_id: "xyz", user_id: 1, site_id: 10, seq: 1)
    resp = FakeAsync.new
    current.async_response = resp
    current.subscribe('test', -1)
    @manager.add_client(current)

    @manager.remove_client(replaced)

    @manager.lookup_client("xyz").must_equal current
    m = MessageBus::Message.new(1, 1, "test", "data")
    m.site_id = 10
    @manager.notify_clients(m)
    resp.sent.wont_be_nil
  end

  it "should be able to lookup an identical client" do
    @manager.lookup_client(@client.client_id).must_equal @client
  end

  it "should not notify clients on incorrect site" do
    m = MessageBus::Message.new(1, 1, "test", "data")
    m.site_id = 9
    @manager.notify_clients(m)
    assert_nil @resp.sent
  end

  it "should notify clients on the correct site" do
    m = MessageBus::Message.new(1, 1, "test", "data")
    m.site_id = 10
    @manager.notify_clients(m)
    @resp.sent.wont_equal nil
  end

  it "should strip site id and user id from the payload delivered" do
    m = MessageBus::Message.new(1, 1, "test", "data")
    m.user_ids = [1]
    m.site_id = 10
    @manager.notify_clients(m)
    parsed = JSON.parse(@resp.sent)
    assert_nil parsed[0]["site_id"]
    assert_nil parsed[0]["user_id"]
  end

  it "should not deliver unselected" do
    m = MessageBus::Message.new(1, 1, "test", "data")
    m.user_ids = [5]
    m.site_id = 10
    @manager.notify_clients(m)
    assert_nil @resp.sent
  end

  it "should prune empty channel and site_id entries from subscriptions after removing clients" do
    client1 = MessageBus::Client.new(client_id: "abc", user_id: 1, site_id: 20)
    client1.subscribe('test', -1)
    @manager.add_client(client1)

    client2 = MessageBus::Client.new(client_id: "def", user_id: 2, site_id: 20)
    client2.subscribe('test', -1)
    @manager.add_client(client2)

    @manager.remove_client(client1)

    subscriptions = @manager.instance_variable_get(:@subscriptions)
    assert subscriptions[client1.site_id].key?('test')
    assert subscriptions[client1.site_id]['test'].include?(client2.client_id)
    refute subscriptions[client1.site_id]['test'].include?(client1.client_id)

    @manager.remove_client(client2)

    subscriptions = @manager.instance_variable_get(:@subscriptions)
    assert_nil subscriptions.dig(client1.site_id, 'test')
    assert_nil subscriptions[client1.site_id]
  end
end

describe MessageBus::ConnectionManager, "notifying and subscribing concurrently" do
  it "does not subscribe incorrect clients" do
    manager = MessageBus::ConnectionManager.new

    client1 = MessageBus::Client.new(client_id: "a", seq: 1)
    client2 = MessageBus::Client.new(client_id: "a", seq: 2)

    manager.add_client(client2)
    manager.add_client(client1)

    manager.lookup_client("a").must_equal client2
  end

  it "is thread-safe" do
    @bus = MessageBus
    @manager = MessageBus::ConnectionManager.new(@bus)

    client_threads = 10.times.map do |id|
      Thread.new do
        @client = MessageBus::Client.new(client_id: "xyz_#{id}", site_id: 10)
        @resp = FakeAsync.new
        @client.async_response = @resp
        @client.subscribe("test", -1)
        @manager.add_client(@client)
        @client.cleanup_timer = FakeTimer.new
        1
      end
    end

    subscriber_threads = 10.times.map do |id|
      Thread.new do
        m = MessageBus::Message.new(1, id, "test", "data_#{id}")
        m.site_id = 10
        @manager.notify_clients(m)
        1
      end
    end

    client_threads.each(&:join).map(&:value).must_equal([1] * 10)
    subscriber_threads.each(&:join).map(&:value).must_equal([1] * 10)
  end
end
