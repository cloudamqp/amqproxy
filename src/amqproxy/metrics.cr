module AMQProxy
  # Thread-safe in-memory registry for per-user Prometheus metrics.
  # Snapshot methods return duplicates taken under `@lock` so HTTP scrapes
  # do not block active client or upstream fibers.
  class Metrics
    alias UserVhostKey = NamedTuple(user: String, vhost: String)
    alias PublishKey = NamedTuple(user: String, vhost: String, exchange: String)
    alias QueueKey = NamedTuple(user: String, vhost: String, queue: String)

    @lock = Mutex.new
    @published_messages = Hash(PublishKey, UInt64).new(0_u64)
    @published_bytes = Hash(PublishKey, UInt64).new(0_u64)
    @returned_messages = Hash(PublishKey, UInt64).new(0_u64)
    @delivered_messages = Hash(QueueKey, UInt64).new(0_u64)
    @redelivered_messages = Hash(QueueKey, UInt64).new(0_u64)
    @queue_declares = Hash(QueueKey, UInt64).new(0_u64)
    @active_consumers = Hash(QueueKey, Int64).new(0_i64)
    @open_channels = Hash(UserVhostKey, Int64).new(0_i64)
    @channel_opens = Hash(UserVhostKey, UInt64).new(0_u64)

    def record_publish(user : String, vhost : String, exchange : String, body_size : UInt64 = 0_u64) : Nil
      ex = exchange.empty? ? "(default)" : exchange
      key = {user: user, vhost: vhost, exchange: ex}
      @lock.synchronize do
        @published_messages[key] &+= 1_u64
        @published_bytes[key] &+= body_size
      end
    end

    def record_return(user : String, vhost : String, exchange : String) : Nil
      ex = exchange.empty? ? "(default)" : exchange
      key = {user: user, vhost: vhost, exchange: ex}
      @lock.synchronize do
        @returned_messages[key] &+= 1_u64
      end
    end

    def record_deliver(user : String, vhost : String, queue : String, redelivered : Bool = false) : Nil
      key = {user: user, vhost: vhost, queue: queue}
      @lock.synchronize do
        @delivered_messages[key] &+= 1_u64
        @redelivered_messages[key] &+= 1_u64 if redelivered
      end
    end

    def record_queue_declare(user : String, vhost : String, queue : String) : Nil
      q = queue.empty? ? "(anonymous)" : queue
      key = {user: user, vhost: vhost, queue: q}
      @lock.synchronize do
        @queue_declares[key] &+= 1_u64
      end
    end

    def increment_consumer(user : String, vhost : String, queue : String) : Nil
      key = {user: user, vhost: vhost, queue: queue}
      @lock.synchronize do
        @active_consumers[key] += 1_i64
      end
    end

    def decrement_consumer(user : String, vhost : String, queue : String) : Nil
      key = {user: user, vhost: vhost, queue: queue}
      @lock.synchronize do
        next unless @active_consumers.has_key?(key)
        count = @active_consumers[key] - 1_i64
        if count <= 0_i64
          @active_consumers.delete(key)
        else
          @active_consumers[key] = count
        end
      end
    end

    def increment_channel(user : String, vhost : String) : Nil
      key = {user: user, vhost: vhost}
      @lock.synchronize do
        @open_channels[key] += 1_i64
        @channel_opens[key] &+= 1_u64
      end
    end

    def decrement_channel(user : String, vhost : String) : Nil
      key = {user: user, vhost: vhost}
      @lock.synchronize do
        next unless @open_channels.has_key?(key)
        count = @open_channels[key] - 1_i64
        if count <= 0_i64
          @open_channels.delete(key)
        else
          @open_channels[key] = count
        end
      end
    end

    def published_messages_snapshot : Hash(PublishKey, UInt64)
      @lock.synchronize { @published_messages.dup }
    end

    def published_bytes_snapshot : Hash(PublishKey, UInt64)
      @lock.synchronize { @published_bytes.dup }
    end

    def returned_messages_snapshot : Hash(PublishKey, UInt64)
      @lock.synchronize { @returned_messages.dup }
    end

    def delivered_messages_snapshot : Hash(QueueKey, UInt64)
      @lock.synchronize { @delivered_messages.dup }
    end

    def redelivered_messages_snapshot : Hash(QueueKey, UInt64)
      @lock.synchronize { @redelivered_messages.dup }
    end

    def queue_declares_snapshot : Hash(QueueKey, UInt64)
      @lock.synchronize { @queue_declares.dup }
    end

    def active_consumers_snapshot : Hash(QueueKey, Int64)
      @lock.synchronize { @active_consumers.dup }
    end

    def open_channels_snapshot : Hash(UserVhostKey, Int64)
      @lock.synchronize { @open_channels.dup }
    end

    def channel_opens_snapshot : Hash(UserVhostKey, UInt64)
      @lock.synchronize { @channel_opens.dup }
    end
  end
end
