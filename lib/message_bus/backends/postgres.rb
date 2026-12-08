# frozen_string_literal: true

require 'pg'

module MessageBus
  module Backends
    # The Postgres backend stores published messages in a single Postgres table
    # with only global IDs, and an index on channel name and ID for fast
    # per-channel lookup. All queries are implemented as prepared statements
    # to reduce the wire-chatter during use. In addition to storage in the
    # table, messages are published using `pg_notify`; this is used for
    # actively subscribed message_bus servers to consume published messages in
    # real-time while connected and forward them to subscribers, while catch-up
    # is performed from the backlog table.
    #
    # @note This backend diverges from the standard in Base in the following ways:
    #
    #   * Does not support in-memory buffering of messages on publication
    #   * Does not expire backlogs until they are published to
    #
    # @see Base general information about message_bus backends
    class Postgres < Base
      # Raised inside the subscriber thread to make it drop its LISTEN
      # connection and reconnect. See {Postgres#request_reconnect}.
      ReconnectRequested = Class.new(StandardError)

      class Client
        INHERITED_CONNECTIONS = []

        class Listener
          attr_reader :do_sub, :do_unsub, :do_message

          def subscribe(&block)
            @do_sub = block
          end

          def unsubscribe(&block)
            @do_unsub = block
          end

          def message(&block)
            @do_message = block
          end
        end

        def initialize(config)
          @config = config
          @listening_on = {}
          @available = []
          @allocated = {}
          @subscribe_connection = nil
          @reconnect_requested = false
          @subscribed = false
          @mutex = Mutex.new
          @pid = Process.pid
        end

        def add(channel, value)
          hold { |conn| exec_prepared(conn, 'insert_message', [channel, value]) { |r| r.getvalue(0, 0).to_i } }
        end

        def clear_global_backlog(backlog_id, num_to_keep)
          if backlog_id > num_to_keep
            hold { |conn| exec_prepared(conn, 'clear_global_backlog', [backlog_id - num_to_keep]) }
            nil
          end
        end

        def clear_channel_backlog(channel, backlog_id, num_to_keep)
          hold { |conn| exec_prepared(conn, 'clear_channel_backlog', [channel, backlog_id, num_to_keep]) }
          nil
        end

        def expire(max_backlog_age)
          hold { |conn| exec_prepared(conn, 'expire', [max_backlog_age]) }
          nil
        end

        def backlog(channel, backlog_id)
          hold do |conn|
            exec_prepared(conn, 'channel_backlog', [channel, backlog_id]) { |r| r.values.each { |a| a[0] = a[0].to_i } }
          end || []
        end

        def global_backlog(backlog_id)
          hold do |conn|
            exec_prepared(conn, 'global_backlog', [backlog_id]) { |r| r.values.each { |a| a[0] = a[0].to_i } }
          end || []
        end

        def get_value(channel, id)
          hold { |conn| exec_prepared(conn, 'get_message', [channel, id]) { |r| r.getvalue(0, 0) } }
        end

        def after_fork
          @mutex = Mutex.new
          @pid = Process.pid
          INHERITED_CONNECTIONS.concat(@available)
          @available.clear
          @listening_on.clear
          @subscribe_connection = nil
          @reconnect_requested = false
          @subscribed = false
        end

        # Dangerous, drops the message_bus table containing the backlog if it exists.
        def reset!
          hold do |conn|
            conn.exec 'DROP TABLE IF EXISTS message_bus'
            create_table(conn)
          end
        end

        def destroy
          sync do
            @available.each(&:close)
            @available.clear
          end
        end

        # use with extreme care, will nuke all of the data
        def expire_all_backlogs!(site_id: nil)
          if site_id
            hold { |conn| exec_prepared(conn, 'expire_site_backlogs', ["#{MessageBus::Implementation::ENCODE_SITE_TOKEN}#{site_id}"]) }
            nil
          else
            reset!
          end
        end

        def max_id(channel = nil)
          block = proc do |r|
            if r.ntuples > 0
              r.getvalue(0, 0).to_i
            else
              0
            end
          end

          if channel
            hold { |conn| exec_prepared(conn, 'max_channel_id', [channel], &block) }
          else
            hold { |conn| exec_prepared(conn, 'max_id', &block) }
          end
        end

        def max_ids(*channels)
          block = proc do |pg_result|
            ids = Array.new(channels.size, 0)
            pg_result.ntuples.times do |i|
              channel = pg_result.getvalue(i, 0)
              max_id = pg_result.getvalue(i, 1)
              channel_index = channels.index(channel)
              ids[channel_index] = max_id.to_i
            end
            ids
          end

          hold { |conn| exec_prepared(conn, 'max_channel_ids', [PG::TextEncoder::Array.new.encode(channels)], &block) }
        end

        def publish(channel, data)
          hold { |conn| exec_prepared(conn, 'publish', [channel, data]) }
        end

        def subscribe(channel)
          obj = Object.new
          sync do
            @listening_on[channel] = obj
            @reconnect_requested = false
          end
          listener = Listener.new
          yield listener

          conn = @subscribe_connection = raw_pg_connection

          begin
            conn.exec "LISTEN #{channel}"
            listener.do_sub.call
            while listening_on?(channel, obj)
              raise ReconnectRequested if reconnect_requested?

              conn.wait_for_notify(10) do |_, _, payload|
                break unless listening_on?(channel, obj)

                listener.do_message.call(nil, payload)
              end
            end
            listener.do_unsub.call

            conn.exec "UNLISTEN #{channel}"
            nil
          ensure
            @subscribe_connection&.close
            @subscribe_connection = nil
          end
        end

        def unsubscribe
          sync { @listening_on.clear }
        end

        # Sets a flag rather than closing the connection directly, since only
        # the owning thread may touch a PGconn. Picked up by {#subscribe}'s
        # wait_for_notify loop, which raises to trigger the retry in
        # {Postgres#global_subscribe}.
        def request_reconnect
          sync { @reconnect_requested = true }
        end

        private

        def reconnect_requested?
          sync { @reconnect_requested }
        end

        def exec_prepared(conn, *a)
          r = conn.exec_prepared(*a)
          yield r if block_given?
        ensure
          r.clear if r.respond_to?(:clear)
        end

        def create_table(conn)
          sync do
            begin
              conn.exec("SELECT 'message_bus'::regclass")
            rescue PG::UndefinedTable
              conn.exec 'CREATE TABLE message_bus (id bigserial PRIMARY KEY, channel text NOT NULL, value text NOT NULL CHECK (octet_length(value) >= 2), added_at timestamp DEFAULT CURRENT_TIMESTAMP NOT NULL)'
              conn.exec 'CREATE INDEX table_channel_id_index ON message_bus (channel, id)'
              conn.exec 'CREATE INDEX table_added_at_index ON message_bus (added_at)'
            end
          end

          nil
        end

        def hold
          current_pid = Process.pid
          if current_pid != @pid
            after_fork
          end

          if conn = sync { @allocated[Thread.current] }
            return yield(conn)
          end

          begin
            conn = sync { @available.shift } || new_pg_connection
            sync { @allocated[Thread.current] = conn }
            yield conn
          rescue PG::ConnectionBad, PG::UnableToSend => e
            # don't add this connection back to the pool
          ensure
            sync { @allocated.delete(Thread.current) }
            if Process.pid != current_pid
              sync { INHERITED_CONNECTIONS << conn }
            elsif conn && !e
              sync { @available << conn }
            end
          end
        end

        def raw_pg_connection
          PG::Connection.connect(@config[:backend_options] || {})
        end

        def new_pg_connection
          conn = raw_pg_connection

          create_table(conn)

          conn.exec 'PREPARE insert_message AS INSERT INTO message_bus (channel, value) VALUES ($1, $2) RETURNING id'
          conn.exec 'PREPARE clear_global_backlog AS DELETE FROM message_bus WHERE (id <= $1)'
          conn.exec 'PREPARE clear_channel_backlog AS DELETE FROM message_bus WHERE ((channel = $1) AND (id <= (SELECT id FROM message_bus WHERE ((channel = $1) AND (id <= $2)) ORDER BY id DESC LIMIT 1 OFFSET $3)))'
          conn.exec 'PREPARE channel_backlog AS SELECT id, value FROM message_bus WHERE ((channel = $1) AND (id > $2)) ORDER BY id'
          conn.exec 'PREPARE global_backlog AS SELECT id, channel, value FROM message_bus WHERE (id > $1) ORDER BY id'
          conn.exec "PREPARE expire AS DELETE FROM message_bus WHERE added_at < CURRENT_TIMESTAMP - ($1::text || ' seconds')::interval"
          conn.exec 'PREPARE expire_site_backlogs AS DELETE FROM message_bus WHERE right(channel, length($1)) = $1'
          conn.exec 'PREPARE get_message AS SELECT value FROM message_bus WHERE ((channel = $1) AND (id = $2))'
          conn.exec 'PREPARE max_channel_id AS SELECT max(id) FROM message_bus WHERE (channel = $1)'
          conn.exec 'PREPARE max_channel_ids AS SELECT channel, max(id) FROM message_bus WHERE (channel = ANY($1)) GROUP BY channel'
          conn.exec 'PREPARE max_id AS SELECT max(id) FROM message_bus'
          conn.exec 'PREPARE publish AS SELECT pg_notify($1, $2)'

          conn
        end

        def listening_on?(channel, obj)
          sync { @listening_on[channel] } == obj
        end

        def sync
          @mutex.synchronize { yield }
        end
      end

      def self.reset!(config)
        MessageBus::Postgres::Client.new(config).reset!
      end

      # @param [Hash] config
      # @option config [Logger] :logger a logger to which logs will be output
      # @option config [Integer] :clear_every the interval of publications between which the backlog will not be cleared
      # @option config [Hash] :backend_options see PG::Connection.connect for details of which options may be provided
      # @param [Integer] max_backlog_size the largest permitted size (number of messages) for per-channel backlogs; beyond this capacity, old messages will be dropped.
      def initialize(config = {}, max_backlog_size = 1000)
        @config = config
        @max_backlog_size = max_backlog_size
        @max_global_backlog_size = 2000
        # after 7 days inactive backlogs will be removed
        @max_backlog_age = 604800
        @clear_every = config[:clear_every] || 1
        @mutex = Mutex.new
        @client = nil
      end

      # Reconnects to Postgres; used after a process fork, typically triggered by a forking webserver
      # @see Base#after_fork
      def after_fork
        @subscribed = false
        @stopping = false
        @mutex = Mutex.new
        @client&.after_fork
      end

      # (see Base#reset!)
      def reset!
        client.reset!
      end

      # (see Base#destroy)
      def destroy
        client.destroy
      end

      # (see Base#expire_all_backlogs!)
      def expire_all_backlogs!(site_id: nil)
        client.expire_all_backlogs!(site_id: site_id)
      end

      # (see Base#publish)
      # @todo :queue_in_memory NOT SUPPORTED
      def publish(channel, data, opts = nil)
        # TODO in memory queue?

        c = client
        backlog_id = c.add(channel, data)
        msg = MessageBus::Message.new backlog_id, backlog_id, channel, data
        payload = msg.encode
        c.publish postgresql_channel_name, payload
        if backlog_id && backlog_id % clear_every == 0
          max_backlog_size = (opts && opts[:max_backlog_size]) || self.max_backlog_size
          max_backlog_age = (opts && opts[:max_backlog_age]) || self.max_backlog_age
          c.clear_global_backlog(backlog_id, @max_global_backlog_size)
          c.expire(max_backlog_age)
          c.clear_channel_backlog(channel, backlog_id, max_backlog_size)
        end

        backlog_id
      end

      # (see Base#last_id)
      def last_id(channel)
        client.max_id(channel)
      end

      # (see Base#last_ids)
      def last_ids(*channels)
        client.max_ids(*channels)
      end

      # (see Base#backlog)
      def backlog(channel, last_id = 0)
        items = client.backlog channel, last_id.to_i

        items.map! do |id, data|
          MessageBus::Message.new id, id, channel, data
        end
      end

      # (see Base#global_backlog)
      def global_backlog(last_id = 0)
        items = client.global_backlog last_id.to_i

        items.map! do |id, channel, data|
          MessageBus::Message.new id, id, channel, data
        end
      end

      # (see Base#get_message)
      def get_message(channel, message_id)
        if data = client.get_value(channel, message_id)
          MessageBus::Message.new message_id, message_id, channel, data
        else
          nil
        end
      end

      # (see Base#subscribe)
      def subscribe(channel, last_id = nil)
        # trivial implementation for now,
        #   can cut down on connections if we only have one global subscriber
        raise ArgumentError unless block_given?

        global_subscribe(last_id) do |m|
          yield m if m.channel == channel
        end
      end

      # (see Base#global_unsubscribe)
      def global_unsubscribe
        client.publish(postgresql_channel_name, UNSUB_MESSAGE)
        @subscribed = false
      end

      # (see Base#local_unsubscribe)
      def local_unsubscribe
        @stopping = true
        @subscribed = false
        client.unsubscribe
      end

      # (see Base#prepare_subscribe)
      def prepare_subscribe
        @stopping = false
      end

      # (see Base#current_global_id)
      def current_global_id
        client.max_id
      end

      # (see Base#request_reconnect)
      #
      # Flags the subscriber thread instead of closing its connection: a
      # PG::Connection may only be used by its owning thread. The reconnect
      # therefore takes effect when the subscriber's `wait_for_notify` call
      # next returns, so within 10 seconds.
      def request_reconnect
        client.request_reconnect
      end

      # (see Base#global_subscribe)
      def global_subscribe(last_id = nil)
        raise ArgumentError unless block_given?

        highest_id = last_id

        begin
          return if @stopping

          # Seed a cursor if we don't already have one, so that a reconnect
          # (triggered by ReconnectRequested below) always has a replay
          # point and never treats "no explicit last_id" as "never replay".
          highest_id ||= client.max_id

          client.subscribe(postgresql_channel_name) do |on|
            h = {}

            on.subscribe do
              highest_id = process_global_backlog(highest_id) do |m|
                h[m.global_id] = true
                yield m
              end
              h = nil if h.empty?
              @subscribed = true
            end

            on.unsubscribe do
              @subscribed = false
            end

            on.message do |_c, m|
              if m == UNSUB_MESSAGE
                @subscribed = false
                return # rubocop:disable Lint/NonLocalExitFromIterator
              end
              m = MessageBus::Message.decode m

              # If already yielded during the clear backlog when subscribing,
              # don't yield a duplicate copy.
              duplicate = h && h.delete(m.global_id)
              h = nil if h&.empty?

              unless duplicate
                highest_id = m.global_id if m.global_id > highest_id
                yield m
              end
            end
          end
        rescue => error
          @subscribed = false
          return if @stopping

          @config[:logger].warn "#{error} subscribe failed, reconnecting in 1 second. Call stack\n#{error.backtrace.join("\n")}"
          sleep 1
          retry
        end
      end

      private

      def client
        @client || @mutex.synchronize { @client ||= Client.new(@config) }
      end

      def postgresql_channel_name
        db = @config[:db] || 0
        "_message_bus_#{db}"
      end

      def process_global_backlog(highest_id)
        if highest_id > client.max_id
          highest_id = 0
        end

        global_backlog(highest_id).each do |old|
          yield old
          highest_id = old.global_id
        end

        highest_id
      end

      MessageBus::BACKENDS[:postgres] = self
    end
  end
end
