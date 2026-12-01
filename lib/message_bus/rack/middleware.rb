# frozen_string_literal: true

require 'json'

# our little message bus, accepts long polling and polling
module MessageBus::Rack; end

# Accepts requests from subscribers, validates and authenticates them,
# delivers existing messages from the backlog and informs a
# `MessageBus::ConnectionManager` of a connection which is remaining open.
class MessageBus::Rack::Middleware
  # @param [Array<MessageBus::Message>] backlog a list of messages for delivery
  # @return [JSON] a JSON representation of the backlog, compliant with the
  #   subscriber API specification
  def self.backlog_to_json(backlog)
    m = backlog.map do |msg|
      {
        global_id: msg.global_id,
        message_id: msg.message_id,
        channel: msg.channel,
        data: msg.data
      }
    end.to_a
    JSON.dump(m)
  end

  # @return [Boolean] whether the message listener (subscriber) is started or not)
  attr_reader :started_listener

  # Sets up the middleware to receive subscriber client requests and begins
  # listening for messages published on the bus for re-distribution (unless
  # the bus is disabled).
  #
  # @param [Proc] app the rack app
  # @param [Hash] config
  # @option config [MessageBus::Instance] :message_bus (`MessageBus`) a specific instance of message_bus
  def initialize(app, config = {})
    @app = app
    @bus = config[:message_bus] || MessageBus
    @connection_manager = MessageBus::ConnectionManager.new(@bus)
    @started_listener = false
    @base_route = "#{@bus.base_route}message-bus/"
    @base_route_length = @base_route.length
    @broadcast_route = "#{@base_route}broadcast"
    start_listener unless @bus.off?
  end

  # Stops listening for messages on the bus
  # @return [void]
  def stop_listener
    if @subscription
      @bus.unsubscribe(&@subscription)
      @started_listener = false
    end
  end

  # Process an HTTP request from a subscriber client
  # @param [Rack::Request::Env] env the request environment
  def call(env)
    return @app.call(env) unless env['PATH_INFO'].start_with? @base_route

    handle_request(env)
  end

  private

  def handle_request(env)
    # Prevent simple polling from clobbering the session
    # See: https://github.com/discourse/message_bus/issues/257
    if (rack_session_options = env[Rack::RACK_SESSION_OPTIONS])
      rack_session_options[:skip] = true
    end

    # special debug/test route
    if @bus.allow_broadcast? && env['PATH_INFO'] == @broadcast_route
      parsed = Rack::Request.new(env)
      @bus.publish parsed["channel"], parsed["data"]
      return [200, { "content-type" => "text/html" }, ["sent"]]
    end

    client_id = env['PATH_INFO'][@base_route_length..-1].split("/")[0]
    return [404, {}, ["not found"]] unless client_id

    headers = {}
    headers["cache-control"] = "must-revalidate, private, max-age=0"
    headers["content-type"] = "application/json; charset=utf-8"
    headers["pragma"] = "no-cache"
    headers["expires"] = "0"

    if @bus.extra_response_headers_lookup
      @bus.extra_response_headers_lookup.call(env).each do |k, v|
        headers[k] = v
      end
    end

    if env["REQUEST_METHOD"] == "OPTIONS"
      return [200, headers, ["OK"]]
    end

    user_id = @bus.user_id_lookup.call(env) if @bus.user_id_lookup
    group_ids = @bus.group_ids_lookup.call(env) if @bus.group_ids_lookup
    site_id = @bus.site_id_lookup.call(env) if @bus.site_id_lookup

    # close db connection as early as possible
    close_db_connection!

    client = MessageBus::Client.new(message_bus: @bus, client_id: client_id,
                                    user_id: user_id, site_id: site_id, group_ids: group_ids)

    if channels = env['message_bus.channels']
      if seq = env['message_bus.seq']
        client.seq = seq.to_i
      end
      channels.each do |k, v|
        client.subscribe(k, v)
      end
    else
      request = Rack::Request.new(env)
      is_json = request.content_type && request.content_type.include?('application/json')
      data = is_json ? JSON.parse(request.body.read) : request.POST
      data.each do |k, v|
        if k == "__seq"
          client.seq = v.to_i
        else
          client.subscribe(k, v)
        end
      end
    end

    long_polling = @bus.long_polling_enabled? &&
                   env['QUERY_STRING'] !~ /dlp=t/ &&
                   @connection_manager.client_count < @bus.max_active_clients

    allow_chunked = env['SERVER_PROTOCOL'] == 'HTTP/1.1' || env['HTTP_VERSION'] == 'HTTP/1.1'
    allow_chunked &&= !env['HTTP_DONT_CHUNK']
    allow_chunked &&= @bus.chunked_encoding_enabled?

    client.use_chunked = allow_chunked

    hijack = long_polling && env['rack.hijack'] && @bus.rack_hijack_enabled?
    thin_async = long_polling && !hijack && env['async.callback']

    if !hijack && !thin_async
      return [200, headers, [self.class.backlog_to_json(client.backlog)]]
    end

    backlog = nil
    respond_now = false
    client.synchronize do
      # Registering before reading the backlog means a concurrent publish is
      # either in this backlog or pushed to the client once the lock is released.
      registered = add_client_with_timeout(client)
      backlog = registered ? client.backlog : []

      # A superseded poll is answered right away, as it is not registered to
      # receive anything.
      if !registered || (backlog.length > 0 && !allow_chunked)
        respond_now = true
        next
      end

      if hijack
        client.io = env['rack.hijack'].call
        client.headers = headers
      else
        client.async_response = thin_async_response(env, headers, allow_chunked)
      end
      client.deliver_backlog(backlog)
      client.ensure_first_chunk_sent
    end

    if respond_now
      # Outside the client lock: notify_clients holds the manager lock while
      # waiting on client locks.
      @connection_manager.remove_client(client)
      @bus.logger.debug "Delivering backlog #{backlog} to client #{client_id} for user #{user_id}"
      return [200, headers, [self.class.backlog_to_json(backlog)]]
    end

    throw :async if thin_async

    [418, {}, ["I'm a teapot, undefined in spec"]]
  rescue => e
    if @bus.on_middleware_error && result = @bus.on_middleware_error.call(env, e)
      result
    else
      raise
    end
  end

  def close_db_connection!
    # IMPORTANT
    # ConnectionManagement in Rails puts a BodyProxy around stuff
    #  this means connections are not returned until rack.async is
    #  closed
    if defined? ActiveRecord::Base.connection_handler
      if Gem::Version.new(Rails.version) >= "7.1"
        ActiveRecord::Base.connection_handler.clear_active_connections!(:all)
      else
        ActiveRecord::Base.connection_handler.clear_active_connections!
      end
    elsif defined? ActiveRecord::Base.clear_active_connections!
      ActiveRecord::Base.clear_active_connections!
    end
  end

  def add_client_with_timeout(client)
    return false if !@connection_manager.add_client(client)

    client.cleanup_timer = @bus.timer.queue(@bus.long_polling_interval.to_f / 1000) {
      begin
        client.close
        @connection_manager.remove_client(client)
      rescue
        @bus.logger.warn "Failed to clean up client properly: #{$!} #{$!.backtrace}"
      end
    }

    true
  end

  def thin_async_response(env, headers, allow_chunked)
    # load extension if needed
    begin
      response = Thin::AsyncResponse.new(env)
    rescue NameError
      require 'message_bus/rack/thin_ext'
      response = Thin::AsyncResponse.new(env)
    end

    headers.each do |k, v|
      response.headers[k] = v
    end

    if allow_chunked
      response.headers["x-content-type-options"] = "nosniff"
      response.headers["transfer-encoding"] = "chunked"
      response.headers["content-type"] = "text/plain; charset=utf-8"
    end

    response.status = 200
    response
  end

  def start_listener
    unless @started_listener

      thin = defined?(Thin::Server) && ObjectSpace.each_object(Thin::Server).to_a.first
      thin_running = thin && thin.running?

      @subscription = @bus.subscribe do |msg|
        run = proc do
          begin
            @connection_manager.notify_clients(msg) if @connection_manager
          rescue
            @bus.logger.warn "Failed to notify clients: #{$!} #{$!.backtrace}"
          end
        end

        if thin_running
          EM.next_tick(&run)
        else
          @bus.timer.queue(&run)
        end

        @started_listener = true
      end
    end
  end
end
