require "socket"
require "amq-protocol"
require "./version"
require "./metrics"
require "./upstream"
require "./records"

module AMQProxy
  class Client
    Log = ::Log.for(self)
    getter credentials : Credentials
    @channel_map = Hash(UInt16, UpstreamChannel).new
    @lock = Mutex.new
    @frame_max : UInt32
    @channel_max : UInt16
    @heartbeat : UInt16
    @last_read = Time.instant
    @last_write = Time.instant
    @done = Channel(Nil).new
    @closing = false
    @remote_address : String
    @metrics : Metrics
    @metrics_lock = Mutex.new
    # AMQP 0-9-1 Basic.Deliver carries only consumer_tag (not queue name), so we
    # correlate Consume/ConsumeOk and Get/GetOk/GetEmpty FIFO per channel.
    MAX_RETIRED_CONSUMERS_PER_CHANNEL = 64
    @pending_declares = Hash(UInt16, Deque(Tuple(UInt64, String))).new
    @declare_seq = Hash(UInt16, UInt64).new(0_u64)
    @last_queue_seq = Hash(UInt16, UInt64).new(0_u64)
    @last_declared_queue = Hash(UInt16, String).new
    @pending_consumes = Hash(UInt16, Deque(String)).new
    @pending_gets = Hash(UInt16, Deque(String)).new
    # Indexed by channel so channel cleanup is O(consumers on channel), and split
    # into active vs correlation maps so no-wait cancels stop counting active
    # consumers while still attributing in-flight deliveries (bounded by
    # MAX_RETIRED_CONSUMERS_PER_CHANNEL).
    @active_consumers = Hash(UInt16, Hash(String, String)).new
    @consumer_queues = Hash(UInt16, Hash(String, String)).new
    @retired_consumers = Hash(UInt16, Deque(String)).new
    # Tracked as a set to avoid double-decrementing when both Close and CloseOk
    # are observed for the same channel (or during disconnect cleanup).
    @open_channels = Set(UInt16).new

    # The largest frame we offer the client in Connection#Tune, the client can
    # only negotiate it down, so it's also the limit we enforce when reading
    FRAME_MAX = 131_072_u32

    # How long a client gets to answer our Connection#Close before we close the
    # socket, a client that never reads would otherwise stay connected forever
    CLOSE_TIMEOUT = 5.seconds

    def initialize(@tcp_socket : TCPSocket, @close_timeout : Time::Span = CLOSE_TIMEOUT, @metrics : Metrics = Metrics.new)
      @remote_address = @tcp_socket.remote_address.to_s
      set_socket_options(@tcp_socket)
      @socket = AMQ::Protocol::Stream.new(@tcp_socket, FRAME_MAX)
      tune_ok, @credentials = negotiate(@tcp_socket, @socket)
      @frame_max = tune_ok.frame_max
      @channel_max = tune_ok.channel_max
      @heartbeat = tune_ok.heartbeat
    end

    # Keep a buffer of publish frames
    # Only send to upstream when the full message is received
    @publish_buffers = Hash(UInt16, PublishBuffer).new

    private class PublishBuffer
      getter publish : AMQ::Protocol::Frame::Basic::Publish
      property! header : AMQ::Protocol::Frame::Header?
      getter bodies = Array(AMQ::Protocol::Frame::BytesBody).new

      def initialize(@publish)
      end

      def full?
        header.body_size == @bodies.sum &.body_size
      end
    end

    private def finish_publish(channel)
      buffer = @publish_buffers[channel]
      if upstream_channel = @channel_map[channel]
        upstream_channel.write(buffer.publish)
        upstream_channel.write(buffer.header)
        buffer.bodies.each do |body|
          upstream_channel.write(body)
        end
        @metrics.record_publish(@credentials.user, @credentials.vhost, buffer.publish.exchange, buffer.header.body_size)
        if buffer.publish.exchange.empty?
          @metrics.record_publish_to_queue(@credentials.user, @credentials.vhost, buffer.publish.routing_key)
        end
      end
    ensure
      @publish_buffers.delete channel
    end

    private def record_channel_open(channel : UInt16) : Nil
      return unless @metrics.enabled?
      added = @metrics_lock.synchronize { @open_channels.add?(channel) }
      @metrics.increment_channel(@credentials.user, @credentials.vhost) if added
    end

    private def record_client_frame_metrics(frame : AMQ::Protocol::Frame) : Nil
      return unless @metrics.enabled?
      case frame
      when AMQ::Protocol::Frame::Queue::Declare
        record_client_queue_declare(frame)
      when AMQ::Protocol::Frame::Exchange::Declare
        @metrics.record_exchange_declare(@credentials.user, @credentials.vhost, frame.exchange_name) unless frame.passive
      when AMQ::Protocol::Frame::Basic::Consume
        record_client_consume(frame)
      when AMQ::Protocol::Frame::Basic::Get
        @metrics_lock.synchronize do
          queue = resolve_queue(frame.channel, frame.queue)
          (@pending_gets[frame.channel] ||= Deque(String).new) << queue
        end
      when AMQ::Protocol::Frame::Basic::Cancel
        record_cancel_ok(frame.channel, frame.consumer_tag, retain_correlation: true) if frame.no_wait
      when AMQ::Protocol::Frame::Basic::CancelOk
        record_cancel_ok(frame.channel, frame.consumer_tag, retain_correlation: false)
      end
    end

    private def record_client_queue_declare(frame : AMQ::Protocol::Frame::Queue::Declare) : Nil
      # A passive declare only checks that the queue exists: it creates nothing and needs no configure permission.
      @metrics.record_queue_declare(@credentials.user, @credentials.vhost, frame.queue_name) unless frame.passive
      @metrics_lock.synchronize do
        seq = (@declare_seq[frame.channel] &+= 1_u64)
        # Empty until DeclareOk gives the generated name: no name is better than the one of the previous queue.
        @last_declared_queue[frame.channel] = frame.queue_name
        @last_queue_seq[frame.channel] = seq
        unless frame.no_wait
          (@pending_declares[frame.channel] ||= Deque(Tuple(UInt64, String)).new) << {seq, frame.queue_name}
        end
      end
    end

    private def record_client_consume(frame : AMQ::Protocol::Frame::Basic::Consume) : Nil
      if frame.no_wait
        return if frame.consumer_tag.empty?
        previous = @metrics_lock.synchronize do
          queue = resolve_queue(frame.channel, frame.queue)
          (@consumer_queues[frame.channel] ||= Hash(String, String).new)[frame.consumer_tag] = queue
          active = (@active_consumers[frame.channel] ||= Hash(String, String).new)
          prev = active.put(frame.consumer_tag, queue) { nil }
          {queue, prev}
        end
        queue, prev = previous
        @metrics.decrement_consumer(@credentials.user, @credentials.vhost, prev) if prev
        @metrics.increment_consumer(@credentials.user, @credentials.vhost, queue)
      else
        @metrics_lock.synchronize do
          queue = resolve_queue(frame.channel, frame.queue)
          (@pending_consumes[frame.channel] ||= Deque(String).new) << queue
        end
      end
    end

    private def record_upstream_frame_metrics(frame : AMQ::Protocol::Frame) : Nil
      return unless @metrics.enabled?
      case frame
      when AMQ::Protocol::Frame::Queue::DeclareOk
        # Recorded before flushing in #write to avoid racing subsequent empty-queue operations.
      when AMQ::Protocol::Frame::Basic::ConsumeOk
        record_consume_ok(frame.channel, frame.consumer_tag)
      when AMQ::Protocol::Frame::Basic::Deliver
        queue = @metrics_lock.synchronize { @consumer_queues[frame.channel]?.try(&.[frame.consumer_tag]?) }
        @metrics.record_deliver(@credentials.user, @credentials.vhost, queue, frame.redelivered) if queue
      when AMQ::Protocol::Frame::Basic::Return
        @metrics.record_return(@credentials.user, @credentials.vhost, frame.exchange)
      when AMQ::Protocol::Frame::Basic::GetOk
        record_get_ok(frame.channel, frame.redelivered)
      when AMQ::Protocol::Frame::Basic::GetEmpty
        queue = pop_pending_get(frame.channel)
        @metrics.record_empty_get(@credentials.user, @credentials.vhost, queue) if queue
      when AMQ::Protocol::Frame::Basic::Cancel
        record_cancel_ok(frame.channel, frame.consumer_tag, retain_correlation: true)
      when AMQ::Protocol::Frame::Basic::CancelOk
        record_cancel_ok(frame.channel, frame.consumer_tag, retain_correlation: false)
      end
    end

    private def record_declare_ok(channel : UInt16, queue_name : String) : Nil
      return unless @metrics.enabled?
      @metrics_lock.synchronize do
        entry = @pending_declares[channel]?.try(&.shift?)
        @pending_declares.delete(channel) if @pending_declares[channel]?.try(&.empty?)
        if entry && !queue_name.empty?
          seq, _ = entry
          if seq >= @last_queue_seq[channel]
            @last_declared_queue[channel] = queue_name
            @last_queue_seq[channel] = seq
          end
        end
      end
    end

    private def record_consume_ok(channel : UInt16, consumer_tag : String) : Nil
      result = @metrics_lock.synchronize do
        q = @pending_consumes[channel]?.try(&.shift?)
        prev = nil.as(String?)
        if q
          @pending_consumes.delete(channel) if @pending_consumes[channel]?.try(&.empty?)
          (@consumer_queues[channel] ||= Hash(String, String).new)[consumer_tag] = q
          active = (@active_consumers[channel] ||= Hash(String, String).new)
          prev = active.put(consumer_tag, q) { nil }
        end
        {q, prev}
      end
      queue, prev = result
      @metrics.decrement_consumer(@credentials.user, @credentials.vhost, prev) if prev
      @metrics.increment_consumer(@credentials.user, @credentials.vhost, queue) if queue
    end

    private def record_get_ok(channel : UInt16, redelivered : Bool) : Nil
      queue = pop_pending_get(channel)
      @metrics.record_deliver(@credentials.user, @credentials.vhost, queue, redelivered) if queue
    end

    private def pop_pending_get(channel : UInt16) : String?
      @metrics_lock.synchronize do
        q = @pending_gets[channel]?.try(&.shift?)
        @pending_gets.delete(channel) if @pending_gets[channel]?.try(&.empty?)
        q
      end
    end

    private def record_cancel_ok(channel : UInt16, consumer_tag : String, retain_correlation : Bool = false) : Nil
      queue = @metrics_lock.synchronize do
        removed = nil.as(String?)
        if active = @active_consumers[channel]?
          removed = active.delete(consumer_tag)
          @active_consumers.delete(channel) if active.empty?
        end
        if retain_correlation
          if removed
            retired = (@retired_consumers[channel] ||= Deque(String).new)
            retired.delete(consumer_tag)
            retired << consumer_tag
            while retired.size > MAX_RETIRED_CONSUMERS_PER_CHANNEL
              old_tag = retired.shift
              next if @active_consumers[channel]?.try(&.has_key?(old_tag))
              if corr = @consumer_queues[channel]?
                corr.delete(old_tag)
                @consumer_queues.delete(channel) if corr.empty?
              end
            end
          end
        elsif corr = @consumer_queues[channel]?
          corr.delete(consumer_tag)
          @consumer_queues.delete(channel) if corr.empty?
        end
        removed
      end
      @metrics.decrement_consumer(@credentials.user, @credentials.vhost, queue) if queue
    end

    private def resolve_queue(channel : UInt16, queue : String) : String
      queue.empty? ? (@last_declared_queue[channel]? || "") : queue
    end

    private def cleanup_channel_metrics(channel : UInt16) : Nil
      return unless @metrics.enabled?
      removed_queues = Array(String).new
      was_open = false
      @metrics_lock.synchronize do
        was_open = @open_channels.delete(channel)
        @pending_declares.delete(channel)
        @declare_seq.delete(channel)
        @last_queue_seq.delete(channel)
        @last_declared_queue.delete(channel)
        @pending_consumes.delete(channel)
        @pending_gets.delete(channel)
        @consumer_queues.delete(channel)
        @retired_consumers.delete(channel)
        if active = @active_consumers.delete(channel)
          active.each_value { |queue| removed_queues << queue }
        end
      end
      @metrics.decrement_channel(@credentials.user, @credentials.vhost) if was_open
      removed_queues.each do |queue|
        @metrics.decrement_consumer(@credentials.user, @credentials.vhost, queue)
      end
    end

    private def cleanup_all_metrics : Nil
      return unless @metrics.enabled?
      removed_queues = Array(String).new
      closed_channels = 0
      @metrics_lock.synchronize do
        closed_channels = @open_channels.size
        @open_channels.clear
        @pending_declares.clear
        @declare_seq.clear
        @last_queue_seq.clear
        @last_declared_queue.clear
        @pending_consumes.clear
        @pending_gets.clear
        @consumer_queues.clear
        @retired_consumers.clear
        @active_consumers.each_value do |consumers|
          consumers.each_value { |queue| removed_queues << queue }
        end
        @active_consumers.clear
      end
      closed_channels.times do
        @metrics.decrement_channel(@credentials.user, @credentials.vhost)
      end
      removed_queues.each do |queue|
        @metrics.decrement_consumer(@credentials.user, @credentials.vhost, queue)
      end
    end

    # frames from enduser
    def read_loop(channel_pool, socket = @socket) # ameba:disable Metrics/CyclomaticComplexity
      Log.context.set(client: @remote_address)
      Log.debug { "Connected" }
      i = 0u64
      if @heartbeat > 0
        # only used to detect a dead peer, heartbeats of our own are sent by the
        # fiber below, on a cadence that doesn't depend on what the client sends
        @tcp_socket.read_timeout = @heartbeat.seconds
        spawn heartbeat_loop((@heartbeat / 2).seconds), name: "Client#heartbeat_loop"
      end
      loop do
        # at the top, so frames discarded below also let other fibers run
        Fiber.yield if (i &+= 1) % 4096 == 0
        frame = socket.next_frame
        @last_read = Time.instant
        if @closing && !frame.is_a?(AMQ::Protocol::Frame::Connection::Close | AMQ::Protocol::Frame::Connection::CloseOk)
          next # the spec requires discarding all but Close/CloseOk after sending Close
        end
        case frame
        when AMQ::Protocol::Frame::Heartbeat # noop
        when AMQ::Protocol::Frame::Connection::CloseOk then return
        when AMQ::Protocol::Frame::Connection::Close
          close_all_upstream_channels(frame.reply_code, frame.reply_text)
          write AMQ::Protocol::Frame::Connection::CloseOk.new
          return
        when AMQ::Protocol::Frame::Channel::Open
          raise "Channel already opened" if @channel_map.has_key? frame.channel
          upstream_channel = channel_pool.get(DownstreamChannel.new(self, frame.channel))
          @channel_map[frame.channel] = upstream_channel
          record_channel_open(frame.channel)
          write AMQ::Protocol::Frame::Channel::OpenOk.new(frame.channel)
        when AMQ::Protocol::Frame::Channel::Close
          cleanup_channel_metrics(frame.channel)
          if upstream_channel = @channel_map.delete(frame.channel)
            # Channel was open, forward close to upstream
            upstream_channel.write(frame)
          else
            # Channel doesn't exist
            close_connection(504_u16, "CHANNEL_ERROR - Channel #{frame.channel} not open", frame)
          end
        when AMQ::Protocol::Frame::Channel::CloseOk
          # Server closed channel, CloseOk reply to server is already sent
          cleanup_channel_metrics(frame.channel)
          @channel_map.delete(frame.channel)
        when AMQ::Protocol::Frame::Basic::Publish
          @publish_buffers[frame.channel] = PublishBuffer.new(frame)
        when AMQ::Protocol::Frame::Header
          @publish_buffers[frame.channel].header = frame
          finish_publish(frame.channel) if frame.body_size.zero?
        when AMQ::Protocol::Frame::BytesBody
          buffer = @publish_buffers[frame.channel]
          buffer.bodies << frame
          finish_publish(frame.channel) if buffer.full?
        when frame.channel.zero?
          Log.error { "Unexpected connection frame: #{frame}" }
          close_connection(540_u16, "NOT_IMPLEMENTED", frame)
        else
          src_channel = frame.channel
          begin
            if upstream_channel = @channel_map[frame.channel]
              # Record pending state before forwarding so fast broker replies
              # (e.g. ConsumeOk / GetOk) find the correlated queue on read_loop.
              record_client_frame_metrics(frame)
              upstream_channel.write(frame)
            else
              # Channel::Close is sent, waiting for CloseOk
            end
          rescue Upstream::WriteError
            close_channel(src_channel, 500_u16, "UPSTREAM_ERROR")
          rescue KeyError
            close_connection(504_u16, "CHANNEL_ERROR - Channel #{frame.channel} not open", frame)
          end
        end
      rescue ex : Upstream::AccessError
        Log.error { "Access refused, reason: #{ex.message}" }
        close_connection(403_u16, ex.message || "ACCESS_REFUSED")
      rescue ex : Upstream::Error
        Log.error(exception: ex) { "Upstream error" }
        close_connection(503_u16, "UPSTREAM_ERROR - #{ex.message}")
      rescue IO::TimeoutError
        max_idle = 2 * @heartbeat.to_i                                        # the peer is dead only after two missed intervals
        time_since_last_read = (Time.instant - @last_read).total_seconds.to_i # ignore subsecond latency
        if time_since_last_read >= max_idle
          Log.warn { "No frames from client in #{time_since_last_read}s (max #{max_idle}s), closing connection" }
          return
        end
      end
    rescue ex : IO::Error | AMQ::Protocol::Error
      Log.debug { "Disconnected #{ex.inspect}" }
    else
      Log.debug { "Disconnected" }
    ensure
      @done.close
      @tcp_socket.close rescue nil
      cleanup_all_metrics
      close_all_upstream_channels
    end

    # Send heartbeats when we haven't written anything to the client for half
    # the heartbeat interval, the client expects them no matter how much it
    # sends us itself
    private def heartbeat_loop(interval : Time::Span)
      loop do
        select
        when @done.receive?
          break
        when timeout interval
          next if Time.instant - @last_write < interval
          Log.debug { "Sending heartbeat" }
          write AMQ::Protocol::Frame::Heartbeat.new
        end
      end
    end

    private def record_declare_ok_if_needed(frame : AMQ::Protocol::Frame) : Nil
      if frame.is_a?(AMQ::Protocol::Frame::Queue::DeclareOk)
        record_declare_ok(frame.channel, frame.queue_name)
      end
    end

    # Send frame to client, channel id should already be remapped by the caller
    def write(frame : AMQ::Protocol::Frame)
      record_declare_ok_if_needed(frame)
      @lock.synchronize do
        if frame.is_a?(AMQ::Protocol::Frame::Connection::Close)
          return if @closing # already sent, waiting for CloseOk
          @closing = true
        end
        case frame
        when AMQ::Protocol::Frame::BytesBody
          # Upstream might send large frames, split them to support lower client frame_max
          pos = 0u32
          while pos < frame.body_size
            len = Math.min(@frame_max - 8, frame.body_size - pos)
            body_part = AMQ::Protocol::Frame::BytesBody.new(frame.channel, len, frame.body[pos, len])
            @socket.write_bytes body_part, IO::ByteFormat::NetworkEndian
            pos += len
          end
        else
          @socket.write_bytes frame, IO::ByteFormat::NetworkEndian
        end
        @socket.flush unless expect_more_frames?(frame)
        @last_write = Time.instant
      end
      case frame
      when AMQ::Protocol::Frame::Channel::Close,
           AMQ::Protocol::Frame::Channel::CloseOk
        cleanup_channel_metrics(frame.channel)
        @channel_map.delete(frame.channel)
      when AMQ::Protocol::Frame::Connection::Close
        spawn wait_for_close_ok, name: "Client#wait_for_close_ok"
      when AMQ::Protocol::Frame::Connection::CloseOk
        @tcp_socket.close rescue nil
      else
        record_upstream_frame_metrics(frame)
      end
    rescue IO::Error
      # Client closed connection, suppress error
      @tcp_socket.close rescue nil
    end

    # Closing the socket is the only way a client that never reads notices
    # that the connection is closed
    private def wait_for_close_ok
      select
      when @done.receive?
      when timeout @close_timeout
        Log.context.set(client: @remote_address)
        Log.warn { "No Connection#CloseOk from client in #{@close_timeout.total_seconds}s, closing connection" }
        @tcp_socket.close rescue nil
      end
    end

    def close_connection(code, text, frame = nil)
      case frame
      when AMQ::Protocol::Frame::Method
        write AMQ::Protocol::Frame::Connection::Close.new(code, text, frame.class_id, frame.method_id)
      else
        write AMQ::Protocol::Frame::Connection::Close.new(code, text, 0_u16, 0_u16)
      end
    end

    def close_channel(id, code, reason)
      write AMQ::Protocol::Frame::Channel::Close.new(id, code, reason, 0_u16, 0_u16)
    end

    private def close_all_upstream_channels(code = 500_u16, reason = "CLIENT_DISCONNECTED")
      @channel_map.each_value do |upstream_channel|
        upstream_channel.close(code, reason)
      rescue Upstream::WriteError
        Log.debug { "Upstream write error while closing client's channels" }
        next # Nothing to do
      end
      @channel_map.clear
    end

    private def expect_more_frames?(frame) : Bool
      case frame
      when AMQ::Protocol::Frame::Basic::Deliver then true
      when AMQ::Protocol::Frame::Basic::Return  then true
      when AMQ::Protocol::Frame::Basic::GetOk   then true
      when AMQ::Protocol::Frame::Header         then frame.body_size != 0
      else                                           false
      end
    end

    def close
      write AMQ::Protocol::Frame::Connection::Close.new(0_u16,
        "AMQProxy shutdown",
        0_u16, 0_u16)
    end

    def close_socket
      @tcp_socket.close rescue nil
    end

    private def set_socket_options(socket : TCPSocket)
      socket.sync = false
      socket.keepalive = true
      socket.tcp_nodelay = true
      socket.tcp_keepalive_idle = 60
      socket.tcp_keepalive_count = 3
      socket.tcp_keepalive_interval = 10
    end

    private def negotiate(tcp_socket : TCPSocket, socket : AMQ::Protocol::Stream)
      # the protocol header is not a frame, so it can't be read through the stream
      proto = uninitialized UInt8[8]
      tcp_socket.read_fully(proto.to_slice)

      if proto != AMQ::Protocol::PROTOCOL_START_0_9_1 && proto != AMQ::Protocol::PROTOCOL_START_0_9
        socket.write AMQ::Protocol::PROTOCOL_START_0_9_1.to_slice
        socket.flush
        tcp_socket.close
        raise IO::EOFError.new("Invalid protocol start")
      end

      start = AMQ::Protocol::Frame::Connection::Start.new(server_properties: ServerProperties)
      start.to_io(socket, IO::ByteFormat::NetworkEndian)
      socket.flush

      user = password = ""
      start_ok = socket.next_frame.as(AMQ::Protocol::Frame::Connection::StartOk)
      case start_ok.mechanism
      when "PLAIN"
        resp = start_ok.response
        if i = resp.index('\u0000', 1)
          user = resp[1...i]
          password = resp[(i + 1)..-1]
        else
          raise "Invalid authentication information encoding"
        end
      when "AMQPLAIN"
        io = IO::Memory.new(start_ok.response)
        tbl = AMQ::Protocol::Table.from_io(io, IO::ByteFormat::NetworkEndian, start_ok.response.size.to_u32)
        user = tbl["LOGIN"].as(String)
        password = tbl["PASSWORD"].as(String)
      else raise "Unsupported authentication mechanism: #{start_ok.mechanism}"
      end

      tune = AMQ::Protocol::Frame::Connection::Tune.new(frame_max: FRAME_MAX, channel_max: UInt16::MAX, heartbeat: 0_u16)
      tune.to_io(socket, IO::ByteFormat::NetworkEndian)
      socket.flush

      tune_ok = socket.next_frame.as(AMQ::Protocol::Frame::Connection::TuneOk)

      open = socket.next_frame.as(AMQ::Protocol::Frame::Connection::Open)
      vhost = open.vhost

      open_ok = AMQ::Protocol::Frame::Connection::OpenOk.new
      open_ok.to_io(socket, IO::ByteFormat::NetworkEndian)
      socket.flush

      {tune_ok, Credentials.new(user, password, vhost)}
    end

    ServerProperties = AMQ::Protocol::Table.new({
      product:      "AMQProxy",
      version:      VERSION,
      capabilities: {
        consumer_priorities:          true,
        exchange_exchange_bindings:   true,
        "connection.blocked":         true,
        authentication_failure_close: true,
        per_consumer_qos:             true,
        "basic.nack":                 true,
        direct_reply_to:              true,
        publisher_confirms:           true,
        consumer_cancel_notify:       true,
      },
    })

    class Error < Exception; end

    class ReadError < Error; end

    class WriteError < Error; end
  end
end
