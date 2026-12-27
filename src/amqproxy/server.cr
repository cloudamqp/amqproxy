require "socket"
require "log"
require "amq-protocol"
require "uri"
require "./channel_pool"
require "./client"
require "./metrics"
require "./upstream"

module AMQProxy
  class Server
    Log = ::Log.for(self)
    getter metrics : Metrics
    @clients_lock = Mutex.new
    @clients = Array(Client).new

    def self.new(url : URI)
      tls = url.scheme == "amqps"
      host = url.host || "127.0.0.1"
      port = url.port || 5672
      port = 5671 if tls && url.port.nil?
      idle_connection_timeout = url.query_params.fetch("idle_connection_timeout", 5).to_i
      new(host, port, tls, idle_connection_timeout)
    end

    def initialize(upstream_host, upstream_port, upstream_tls, idle_connection_timeout = 5, max_upstream_channels = UInt16::MAX,
                   @client_close_timeout : Time::Span = Client::CLOSE_TIMEOUT, @metrics : Metrics = Metrics.new(enabled: false))
      tls_ctx = OpenSSL::SSL::Context::Client.new if upstream_tls
      @channel_pools = Hash(Credentials, ChannelPool).new do |hash, credentials|
        hash[credentials] = ChannelPool.new(upstream_host, upstream_port, tls_ctx, credentials, idle_connection_timeout, max_upstream_channels)
      end
      Log.info { "Proxy upstream: #{upstream_host}:#{upstream_port} #{upstream_tls ? "TLS" : ""}" }
    end

    def client_connections
      @clients.size
    end

    def upstream_connections
      @channel_pools.each_value.sum &.connections
    end

    def client_connections_by_user : Hash(Metrics::UserVhostKey, Int64)
      counts = Hash(Metrics::UserVhostKey, Int64).new(0_i64)
      @clients_lock.synchronize do
        @clients.each do |client|
          # the upstream server hasn't accepted these credentials (yet)
          next unless @channel_pools[client.credentials]?.try { |pool| pool.connections > 0 }
          key = {user: client.credentials.user, vhost: client.credentials.vhost}
          counts[key] += 1_i64
        end
      end
      counts
    end

    def upstream_connections_by_user : Hash(Metrics::UserVhostKey, Int64)
      counts = Hash(Metrics::UserVhostKey, Int64).new(0_i64)
      @channel_pools.each do |credentials, pool|
        conn_count = pool.connections.to_i64
        next if conn_count <= 0_i64
        key = {user: credentials.user, vhost: credentials.vhost}
        counts[key] += conn_count
      end
      counts
    end

    def listen(address, port)
      listen(TCPServer.new(address, port))
    end

    def listen(@server : TCPServer)
      Log.info { "Proxy listening on #{server.local_address}" }
      loop do
        socket = server.accept? || break
        begin
          addr = socket.remote_address
          spawn handle_connection(socket, addr), name: "Client#read_loop #{addr}"
        rescue IO::Error
          next
        end
      end
      Log.info { "Proxy stopping accepting connections" }
    end

    def stop_accepting_clients
      @server.try &.close
    end

    def disconnect_clients
      Log.info { "Disconnecting clients" }
      @clients_lock.synchronize do
        @clients.each &.close # send Connection#Close frames
      end
    end

    def close_sockets
      Log.info { "Closing client sockets" }
      @clients_lock.synchronize do
        @clients.each &.close_socket # close sockets forcefully
      end
    end

    private def handle_connection(socket, remote_address)
      c = Client.new(socket, @client_close_timeout, @metrics)
      active_client(c) do
        channel_pool = @channel_pools[c.credentials]
        c.read_loop(channel_pool)
      end
    rescue IO::EOFError
      # Client closed connection before/while negotiating
    rescue ex # only raise from constructor, when negotating
      Log.debug(exception: ex) { "Client negotiation failure (#{remote_address}) #{ex.inspect}" }
    ensure
      socket.close rescue nil
    end

    private def active_client(client, &)
      @clients_lock.synchronize do
        @clients << client
      end
      yield client
    ensure
      @clients_lock.synchronize do
        @clients.delete client
      end
    end
  end
end
