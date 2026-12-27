module AMQProxy
  # Thread-safe in-memory registry for per-user Prometheus metrics.
  # Snapshot methods return duplicates taken under `@lock` so HTTP scrapes
  # do not block active client or upstream fibers.
  class Metrics
    alias UserVhostKey = NamedTuple(user: String, vhost: String)
    alias PublishKey = NamedTuple(user: String, vhost: String, exchange: String)
    alias QueueKey = NamedTuple(user: String, vhost: String, queue: String)

    DEFAULT_MAX_SERIES = 10_000
    OVERFLOW_LABEL     = "(other)"

    getter? enabled : Bool
    getter max_series : Int32

    @lock = Mutex.new
    @published_messages = Hash(PublishKey, UInt64).new(0_u64)
    @published_bytes = Hash(PublishKey, UInt64).new(0_u64)
    @published_to_queue = Hash(QueueKey, UInt64).new(0_u64)
    @returned_messages = Hash(PublishKey, UInt64).new(0_u64)
    @exchange_declares = Hash(PublishKey, UInt64).new(0_u64)
    @delivered_messages = Hash(QueueKey, UInt64).new(0_u64)
    @redelivered_messages = Hash(QueueKey, UInt64).new(0_u64)
    @empty_gets = Hash(QueueKey, UInt64).new(0_u64)
    @queue_declares = Hash(QueueKey, UInt64).new(0_u64)
    @active_consumers = Hash(QueueKey, Int64).new(0_i64)
    @open_channels = Hash(UserVhostKey, Int64).new(0_i64)
    @channel_opens = Hash(UserVhostKey, UInt64).new(0_u64)

    @max_series : Int32

    # A max_series of 0 means no limit
    def initialize(@enabled : Bool = true, max_series : Int32 = DEFAULT_MAX_SERIES)
      raise ArgumentError.new("max_series can't be negative") if max_series < 0
      @max_series = max_series.zero? ? Int32::MAX : max_series
    end

    def record_publish(user : String, vhost : String, exchange : String, body_size : UInt64 = 0_u64) : Nil
      return unless @enabled
      ex = exchange.empty? ? "(default)" : exchange
      key = {user: user, vhost: vhost, exchange: ex}
      @lock.synchronize do
        bounded = bounded_publish_key(@published_messages, key)
        @published_messages[bounded] &+= 1_u64
        @published_bytes[bounded] &+= body_size
      end
    end

    # On the default exchange the routing key is the name of the queue.
    # Reply addresses (amq.*) are left out: there is one for each requester.
    def record_publish_to_queue(user : String, vhost : String, queue : String) : Nil
      return if !@enabled || queue.empty? || queue.starts_with?("amq.")
      key = {user: user, vhost: vhost, queue: queue}
      @lock.synchronize do
        bounded = bounded_queue_key(@published_to_queue, key)
        @published_to_queue[bounded] &+= 1_u64
      end
    end

    def record_exchange_declare(user : String, vhost : String, exchange : String) : Nil
      return unless @enabled
      key = {user: user, vhost: vhost, exchange: exchange}
      @lock.synchronize do
        bounded = bounded_publish_key(@exchange_declares, key)
        @exchange_declares[bounded] &+= 1_u64
      end
    end

    def record_return(user : String, vhost : String, exchange : String) : Nil
      return unless @enabled
      ex = exchange.empty? ? "(default)" : exchange
      key = {user: user, vhost: vhost, exchange: ex}
      @lock.synchronize do
        bounded = bounded_publish_key(@returned_messages, key)
        @returned_messages[bounded] &+= 1_u64
      end
    end

    def record_deliver(user : String, vhost : String, queue : String, redelivered : Bool = false) : Nil
      return unless @enabled
      key = {user: user, vhost: vhost, queue: queue}
      @lock.synchronize do
        bounded = bounded_queue_key(@delivered_messages, key)
        @delivered_messages[bounded] &+= 1_u64
        @redelivered_messages[bounded] &+= 1_u64 if redelivered
      end
    end

    def record_empty_get(user : String, vhost : String, queue : String) : Nil
      return unless @enabled
      key = {user: user, vhost: vhost, queue: queue}
      @lock.synchronize do
        bounded = bounded_queue_key(@empty_gets, key)
        @empty_gets[bounded] &+= 1_u64
      end
    end

    def record_queue_declare(user : String, vhost : String, queue : String) : Nil
      return unless @enabled
      q = queue.empty? ? "(anonymous)" : queue
      key = {user: user, vhost: vhost, queue: q}
      @lock.synchronize do
        bounded = bounded_queue_key(@queue_declares, key)
        @queue_declares[bounded] &+= 1_u64
      end
    end

    def increment_consumer(user : String, vhost : String, queue : String) : Nil
      return unless @enabled
      key = {user: user, vhost: vhost, queue: queue}
      @lock.synchronize do
        @active_consumers[key] += 1_i64
      end
    end

    def decrement_consumer(user : String, vhost : String, queue : String) : Nil
      return unless @enabled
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
      return unless @enabled
      key = {user: user, vhost: vhost}
      @lock.synchronize do
        @open_channels[key] += 1_i64
        bounded = bounded_user_vhost_key(@channel_opens, key)
        @channel_opens[bounded] &+= 1_u64
      end
    end

    def decrement_channel(user : String, vhost : String) : Nil
      return unless @enabled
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

    def published_to_queue_snapshot : Hash(QueueKey, UInt64)
      @lock.synchronize { @published_to_queue.dup }
    end

    def exchange_declares_snapshot : Hash(PublishKey, UInt64)
      @lock.synchronize { @exchange_declares.dup }
    end

    def empty_gets_snapshot : Hash(QueueKey, UInt64)
      @lock.synchronize { @empty_gets.dup }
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

    # Overflow keeps the user and the vhost, so that a new user stays visible once the limit is reached. Counters only
    # exist for users the broker has accepted, which bounds the number of overflow series.
    private def bounded_publish_key(hash : Hash(PublishKey, UInt64), key : PublishKey) : PublishKey
      return key if hash.has_key?(key) || hash.size < @max_series
      {user: key[:user], vhost: key[:vhost], exchange: OVERFLOW_LABEL}
    end

    private def bounded_queue_key(hash : Hash(QueueKey, UInt64), key : QueueKey) : QueueKey
      return key if hash.has_key?(key) || hash.size < @max_series
      {user: key[:user], vhost: key[:vhost], queue: OVERFLOW_LABEL}
    end

    private def bounded_user_vhost_key(hash : Hash(UserVhostKey, UInt64), key : UserVhostKey) : UserVhostKey
      return key if hash.has_key?(key) || hash.size < @max_series
      {user: OVERFLOW_LABEL, vhost: OVERFLOW_LABEL}
    end
  end
end
