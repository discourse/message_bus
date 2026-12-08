# frozen_string_literal: true

require_relative '../../spec_helper'
require 'json'

describe MessageBus::Instance do
  def new_bus
    bus = MessageBus::Instance.new
    bus.configure(test_config_for_backend(CURRENT_BACKEND))
    bus.keepalive_interval = 0
    bus
  end

  before do
    @buses = []
  end

  after do
    @buses.each do |bus|
      bus.destroy
    rescue StandardError
    end
  end

  it 'resets backend subscribed state across a warmed fork without breaking the parent' do
    test_only :redis

    bus = new_bus
    @buses << bus
    bus.reset!

    parent_received = Queue.new
    bus.subscribe('/warmed-fork') { |msg| parent_received << msg.data }
    wait_for(2000) { bus.backend_instance.subscribed }

    reader, writer = IO.pipe
    ready_reader, ready_writer = IO.pipe

    pid =
      Process.fork do
        reader.close
        ready_reader.close

        child_received = Queue.new
        bus.subscribe('/warmed-fork-child') { |msg| child_received << msg.data }
        bus.after_fork

        subscribed_after = bus.backend_instance.subscribed
        ready_writer.write("ready\n")
        ready_writer.close

        got = child_received.pop(timeout: 5)
        writer.write(JSON.generate(subscribed_after: subscribed_after, got: got))
        writer.close
        exit!(0)
      end

    writer.close
    ready_writer.close

    expect(ready_reader.gets).must_equal "ready\n"
    ready_reader.close

    bus.publish('/warmed-fork-child', 'hello-child')
    bus.publish('/warmed-fork', 'hello-parent')

    _, status = Process.waitpid2(pid)
    expect(status.exitstatus).must_equal 0

    payload = JSON.parse(reader.read)
    reader.close

    expect(payload['subscribed_after']).must_equal true
    expect(payload['got']).must_equal 'hello-child'
    expect(parent_received.pop(timeout: 5)).must_equal 'hello-parent'
  ensure
    [reader, writer, ready_reader, ready_writer].each do |io|
      io.close if io && !io.closed?
    end
  end

  it 'pauses only the local subscriber without unsubscribing sibling instances and replays on resume' do
    test_only :redis

    bus1 = new_bus
    bus2 = new_bus
    @buses << bus1 << bus2
    bus1.reset!

    bus1_msgs = Queue.new
    bus2_msgs = Queue.new

    bus1.subscribe('/local-pause') { |msg| bus1_msgs << msg.data }
    bus2.subscribe('/local-pause') { |msg| bus2_msgs << msg.data }
    wait_for(2000) { bus1.backend_instance.subscribed && bus2.backend_instance.subscribed }

    bus1.publish('/local-pause', 'before')
    expect(bus1_msgs.pop(timeout: 5)).must_equal 'before'
    expect(bus2_msgs.pop(timeout: 5)).must_equal 'before'

    cursor = bus1.pause_subscriber(timeout: 5)
    expect(cursor).must_be_kind_of Integer
    expect(bus1.listening?).wont_equal true
    expect(bus1.backend_instance.subscribed).must_equal false
    expect(bus2.listening?).must_equal true
    expect(bus2.backend_instance.subscribed).must_equal true

    bus2.publish('/local-pause', 'while-paused')
    expect(bus2_msgs.pop(timeout: 5)).must_equal 'while-paused'

    bus1.resume_subscriber(last_id: cursor)
    expect(bus1.listening?).must_equal true
    expect(bus1_msgs.pop(timeout: 5)).must_equal 'while-paused'

    bus2.publish('/local-pause', 'after-resume')
    expect(bus1_msgs.pop(timeout: 5)).must_equal 'after-resume'
    expect(bus2_msgs.pop(timeout: 5)).must_equal 'after-resume'
  end

  it 'replays messages published between pause_subscriber and child after_fork(last_id:)' do
    test_only :redis

    bus = new_bus
    publisher = new_bus
    @buses << bus << publisher
    bus.reset!

    received = Queue.new
    bus.subscribe('/refork-replay') { |msg| received << msg.data }
    wait_for(2000) { bus.backend_instance.subscribed }

    publisher.publish('/refork-replay', 'before-fork')
    expect(received.pop(timeout: 5)).must_equal 'before-fork'

    cursor = bus.pause_subscriber(timeout: 5)
    expect(cursor).must_be_kind_of Integer

    publisher.publish('/refork-replay', 'during-fork')

    reader, writer = IO.pipe
    pid =
      Process.fork do
        reader.close
        bus.after_fork(last_id: cursor)
        got = received.pop(timeout: 5)
        writer.write(got.to_s)
        writer.close
        exit!(0)
      end

    writer.close
    _, status = Process.waitpid2(pid)
    expect(status.exitstatus).must_equal 0
    expect(reader.read).must_equal 'during-fork'
    reader.close

    bus.resume_subscriber(last_id: cursor)
    expect(received.pop(timeout: 5)).must_equal 'during-fork'
  ensure
    reader.close if reader && !reader.closed?
    writer.close if writer && !writer.closed?
  end
end
