# frozen_string_literal: true

require "redis"
require "digest"

module MessageBus
  module Backends
    # The Redis backend stores published messages in Redis sorted sets (using
    # ZADD, where the score is the message ID), one for each channel (where
    # the full message is stored), and also in a global backlog as a simple
    # pointer to the respective channel and channel-specific ID. In addition,
    # publication publishes full messages to a Redis PubSub channel; this is
    # used for actively subscribed message_bus servers to consume published
    # messages in real-time while connected and forward them to subscribers,
    # while catch-up is performed from the backlog sorted sets.
    #
    # Message lookup is performed using the Redis ZRANGEBYSCORE command, and
    # backlog trimming uses ZREMRANGEBYSCORE. The last used channel-specific
    # and global IDs are stored as integers in simple Redis keys and
    # incremented on publication.
    #
    # Publication is implemented using a Lua script to ensure that it is
    # atomic and messages are not corrupted by parallel publication.
    #
    # @note This backend diverges from the standard in Base in the following ways:
    #
    #   * `max_backlog_age` options in this backend differ from the behaviour of
    #     other backends, in that either no messages are removed (when
    #     publications happen more regularly than this time-frame) or all
    #     messages are removed (when no publication happens during this
    #     time-frame).
    #
    # @see Base general information about message_bus backends
    class Redis < Base
      class BackLogOutOfOrder < StandardError
        attr_accessor :highest_id

        def initialize(highest_id)
          @highest_id = highest_id
        end
      end

      # @param [Hash] config
      # @option config [Hash] :redis_config options for the redis connection (see https://github.com/redis/redis-rb)
      # @option config [Logger] :logger a logger to which logs will be output
      # @option config [Boolean] :enable_redis_logger (false) whether or not to enable logging by the underlying Redis library
      # @option config [Integer] :clear_every (1) the interval of publications between which the backlog will not be cleared
      # @param [Integer] max_backlog_size the largest permitted size (number of messages) for per-channel backlogs; beyond this capacity, old messages will be dropped.
      def initialize(config = {}, max_backlog_size = 1000)
        @config = config.dup
        @redis_config = config[:redis_config].dup || {}
        @clear_every = config[:clear_every] || 1
        @logger = @config[:logger]
        @config[:logger] = nil unless @config[:enable_redis_logger]
        @max_backlog_size = max_backlog_size
        @max_global_backlog_size = 2000
        @max_in_memory_publish_backlog = 1000
        @in_memory_backlog = []
        @lock = Mutex.new
        @subscriber_mutex = Mutex.new
        @flush_backlog_thread = nil
        @pub_redis = nil
        @subscribed = false
        @stopping = false
        @subscriber_connection = nil
        # after 7 days inactive backlogs will be removed
        @max_backlog_age = 604_800
      end

      # Reconnects to Redis; used after a process fork, typically triggered by a forking webserver
      # @see Base#after_fork
      def after_fork
        @pub_redis&.disconnect!
        @subscriber_connection&.disconnect!
        @subscriber_connection = nil
        @subscribed = false
        @stopping = false
        @flush_backlog_thread = nil
        @lock = Mutex.new
        @subscriber_mutex = Mutex.new
      end

      # (see Base#reset!)
      def reset!
        pub_redis.keys("__mb_*").each { |k| pub_redis.del k }
      end

      # (see Base#destroy)
      def destroy
        @pub_redis&.disconnect!
      end

      # Deletes all backlogs and their data. Does not delete ID pointers, so new publications will get IDs that continue from the last publication before the expiry. Use with extreme caution.
      # @see Base#expire_all_backlogs!
      def expire_all_backlogs!(site_id: nil)
        site_suffix = escape_glob("#{MessageBus::Implementation::ENCODE_SITE_TOKEN}#{site_id}") if site_id
        pub_redis.scan_each(match: "#{backlog_key("*")}#{site_suffix}") { |k| pub_redis.del k }
        pub_redis.del(global_backlog_key) if !site_id
      end

      # Note, the script takes care of all expiry of keys, however
      # we do not expire the global backlog key cause we have no simple way to determine what it should be on publish
      # we do not provide a mechanism to set a global max backlog age, only a per-channel which we can override on publish
      LUA_PUBLISH = <<LUA

      local start_payload = ARGV[1]
      local max_backlog_age = ARGV[2]
      local max_backlog_size = tonumber(ARGV[3])
      local max_global_backlog_size = tonumber(ARGV[4])
      local channel = ARGV[5]
      local clear_every = ARGV[6]

      local global_id_key = KEYS[1]
      local backlog_id_key = KEYS[2]
      local backlog_key = KEYS[3]
      local global_backlog_key = KEYS[4]
      local redis_channel_name = KEYS[5]

      local global_id = redis.call("INCR", global_id_key)
      local backlog_id = redis.call("INCR", backlog_id_key)
      local payload = table.concat({ global_id, backlog_id, start_payload }, "|")
      local global_backlog_message = table.concat({ backlog_id, channel }, "|")

      redis.call("ZADD", backlog_key, backlog_id, payload)
      redis.call("EXPIRE", backlog_key, max_backlog_age)
      redis.call("ZADD", global_backlog_key, global_id, global_backlog_message)
      redis.call("EXPIRE", global_backlog_key, max_backlog_age)
      redis.call("PUBLISH", redis_channel_name, payload)

      redis.call("EXPIRE", backlog_id_key, max_backlog_age)

      if backlog_id > max_backlog_size and backlog_id % clear_every == 0 then
        redis.call("ZREMRANGEBYSCORE", backlog_key, 1, backlog_id - max_backlog_size)
      end

      if global_id > max_global_backlog_size and global_id % clear_every == 0 then
        redis.call("ZREMRANGEBYSCORE", global_backlog_key, 1, global_id - max_global_backlog_size)
      end

      return backlog_id
LUA

      LUA_PUBLISH_SHA1 = Digest::SHA1.hexdigest(LUA_PUBLISH)

      # (see Base#publish)
      def publish(channel, data, opts = nil)
        queue_in_memory = (opts && opts[:queue_in_memory]) != false

        max_backlog_age = (opts && opts[:max_backlog_age]) || self.max_backlog_age
        max_backlog_size = (opts && opts[:max_backlog_size]) || self.max_backlog_size

        redis = pub_redis
        backlog_id_key = backlog_id_key(channel)
        backlog_key = backlog_key(channel)

        msg = MessageBus::Message.new nil, nil, channel, data

        cached_eval(
          redis,
          LUA_PUBLISH,
          LUA_PUBLISH_SHA1,
          argv: [
            msg.encode_without_ids,
            max_backlog_age,
            max_backlog_size,
            max_global_backlog_size,
            channel,
            clear_every,
          ],
          keys: [
            global_id_key,
            backlog_id_key,
            backlog_key,
            global_backlog_key,
            redis_channel_name,
          ],
        )
      rescue ::Redis::ReadOnlyError, ::Redis::CommandError => e
        if queue_in_memory && readonly_exception?(e)
          @lock.synchronize do
            @in_memory_backlog << [channel, data]
            if @in_memory_backlog.length > @max_in_memory_publish_backlog
              @in_memory_backlog.delete_at(0)
              @logger.warn(
                "Dropping old message cause max_in_memory_publish_backlog is full: #{e.message}\n#{e.backtrace.join('\n')}",
              )
            end
          end

          if @flush_backlog_thread == nil
            @lock.synchronize do
              if @flush_backlog_thread == nil
                @flush_backlog_thread = Thread.new { ensure_backlog_flushed }
              end
            end
          end
          nil
        else
          raise
        end
      end

      # (see Base#last_id)
      def last_id(channel)
        backlog_id_key = backlog_id_key(channel)
        pub_redis.get(backlog_id_key).to_i
      end

      # (see Base#last_ids)
      def last_ids(*channels)
        return [] if channels.size == 0
        backlog_id_keys = channels.map { |c| backlog_id_key(c) }
        pub_redis.mget(*backlog_id_keys).map(&:to_i)
      end

      # (see Base#backlog)
      def backlog(channel, last_id = 0)
        redis = pub_redis
        backlog_key = backlog_key(channel)
        items = redis.zrangebyscore backlog_key, last_id.to_i + 1, "+inf"

        items.map { |i| MessageBus::Message.decode(i) }
      end

      # (see Base#global_backlog)
      def global_backlog(last_id = 0)
        items = pub_redis.zrangebyscore global_backlog_key, last_id.to_i + 1, "+inf"

        items.map! do |i|
          pipe = i.index "|"
          message_id = i[0..pipe].to_i
          channel = i[pipe + 1..-1]
          m = get_message(channel, message_id)
          m
        end

        items.compact!
        items
      end

      # (see Base#get_message)
      def get_message(channel, message_id)
        redis = pub_redis
        backlog_key = backlog_key(channel)

        items = redis.zrangebyscore backlog_key, message_id, message_id
        if items && items[0]
          MessageBus::Message.decode(items[0])
        else
          nil
        end
      end

      # (see Base#subscribe)
      def subscribe(channel, last_id = nil)
        # trivial implementation for now,
        #   can cut down on connections if we only have one global subscriber
        raise ArgumentError unless block_given?

        if last_id
          # we need to translate this to a global id, at least give it a shot
          #   we are subscribing on global and global is always going to be bigger than local
          #   so worst case is a replay of a few messages
          message = get_message(channel, last_id)
          last_id = message.global_id if message
        end
        global_subscribe(last_id) { |m| yield m if m.channel == channel }
      end

      # (see Base#global_unsubscribe)
      def global_unsubscribe
        begin
          new_redis = new_redis_connection
          new_redis.publish(redis_channel_name, UNSUB_MESSAGE)
        ensure
          new_redis&.disconnect!
          @subscribed = false
        end
      end

      # (see Base#local_unsubscribe)
      def local_unsubscribe
        conn = nil
        @subscriber_mutex.synchronize do
          @stopping = true
          @subscribed = false
          conn = @subscriber_connection
        end
        conn&.disconnect!
      end

      # (see Base#prepare_subscribe)
      def prepare_subscribe
        @subscriber_mutex.synchronize { @stopping = false }
      end

      # (see Base#current_global_id)
      def current_global_id
        pub_redis.get(global_id_key).to_i
      end

      # (see Base#global_subscribe)
      def global_subscribe(last_id = nil, &blk)
        raise ArgumentError unless block_given?

        highest_id = last_id

        clear_backlog =
          lambda do
            retries = 4
            begin
              highest_id = process_global_backlog(highest_id, retries > 0, &blk)
            rescue BackLogOutOfOrder => e
              highest_id = e.highest_id
              retries -= 1
              sleep(rand(50) / 1000.0)
              retry
            end
          end

        begin
          global_redis = nil
          @subscriber_mutex.synchronize do
            return if @stopping

            global_redis = @subscriber_connection = new_redis_connection
          end

          # Seed a cursor if we don't already have one, so that a reconnect
          # (triggered by request_reconnect below) always has a replay point
          # and never treats "no explicit last_id" as "never replay".
          highest_id ||= current_global_id

          clear_backlog.call(&blk)

          return if @subscriber_mutex.synchronize { @stopping }

          global_redis.subscribe(redis_channel_name) do |on|
            on.subscribe do
              clear_backlog.call(&blk)
              @subscribed = true
            end

            on.unsubscribe { @subscribed = false }

            on.message do |_c, m|
              if m == UNSUB_MESSAGE
                @subscribed = false
                global_redis.unsubscribe
                return # rubocop:disable Lint/NonLocalExitFromIterator
              end
              m = MessageBus::Message.decode m

              # we have 3 options
              #
              # 1. message came in the correct order GREAT, just deal with it
              # 2. message came in the incorrect order COMPLICATED, wait a tiny bit and clear backlog
              # 3. message came in the incorrect order and is lowest than current highest id, reset

              if m.global_id == highest_id + 1
                highest_id = m.global_id
                yield m
              else
                clear_backlog.call(&blk)
              end
            end
          end
        rescue => error
          @subscribed = false
          return if @subscriber_mutex.synchronize { @stopping }

          @logger.warn "#{error} subscribe failed, reconnecting in 1 second. Call stack #{error.backtrace.join("\n")}"
          sleep 1
          global_redis&.disconnect!
          retry
        ensure
          @subscriber_mutex.synchronize do
            @subscriber_connection = nil if @subscriber_connection.equal?(global_redis)
            @subscribed = false
          end
          global_redis&.disconnect!
        end
      end

      # (see Base#request_reconnect)
      def request_reconnect
        @subscriber_connection&.disconnect!
      end

      private

      def new_redis_connection
        ::Redis.new(@redis_config)
      end

      # redis connection used for publishing messages
      def pub_redis
        @pub_redis ||= new_redis_connection
      end

      def redis_channel_name
        db = @redis_config[:db] || 0
        "_message_bus_#{db}"
      end

      def escape_glob(str)
        str.gsub(/[*?\[\]\\]/) { |c| "\\#{c}" }
      end

      def backlog_key(channel)
        "__mb_backlog_n_#{channel}"
      end

      def backlog_id_key(channel)
        "__mb_backlog_id_n_#{channel}"
      end

      def global_id_key
        "__mb_global_id_n"
      end

      def global_backlog_key
        "__mb_global_backlog_n"
      end

      def process_global_backlog(highest_id, raise_error)
        highest_id = 0 if highest_id > current_global_id

        global_backlog(highest_id).each do |old|
          if highest_id + 1 == old.global_id
            yield old
            highest_id = old.global_id
          else
            raise BackLogOutOfOrder.new(highest_id) if raise_error

            if old.global_id > highest_id
              yield old
              highest_id = old.global_id
            end
          end
        end

        highest_id
      end

      def ensure_backlog_flushed
        flushed = false

        while !flushed
          try_again = false

          if is_readonly?
            sleep 1
            next
          end

          @lock.synchronize do
            if @in_memory_backlog.length == 0
              flushed = true
              break
            end

            begin
              # TODO recover special options
              publish(*@in_memory_backlog[0], queue_in_memory: false)
            rescue ::Redis::ReadOnlyError, ::Redis::CommandError => e
              if readonly_exception?(e)
                try_again = true
              else
                @logger.warn(
                  "Dropping undeliverable message: #{e.message}\n#{e.backtrace.join('\n')}",
                )
              end
            rescue => e
              @logger.warn(
                "Dropping undeliverable message: #{e.message}\n#{e.backtrace.join('\n')}",
              )
            end

            @in_memory_backlog.delete_at(0) unless try_again
          end
        end
      ensure
        @lock.synchronize { @flush_backlog_thread = nil }
      end

      def cached_eval(redis, script, script_sha1, params)
        begin
          redis.evalsha script_sha1, params
        rescue ::Redis::CommandError => e
          if e.to_s =~ /^NOSCRIPT/
            redis.eval script, params
          else
            raise
          end
        end
      end

      def is_readonly?
        key = "__mb_is_readonly"

        begin
          # disconnect to force a reconnect when attempting to set the key
          # in case we are not connected to the correct server
          # which can happen when sharing ips
          pub_redis.disconnect!
          pub_redis.set(key, "1")
          false
        rescue ::Redis::ReadOnlyError, ::Redis::CommandError => e
          true if readonly_exception?(e)
        end
      end

      def readonly_exception?(exception)
        exception.is_a?(::Redis::ReadOnlyError) || (exception.is_a?(::Redis::CommandError) && exception.message =~ /^READONLY/)
      end

      MessageBus::BACKENDS[:redis] = self
    end
  end
end
