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
end
