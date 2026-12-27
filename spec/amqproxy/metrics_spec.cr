require "spec"
require "../../src/amqproxy/metrics"
require "../../src/amqproxy/prometheus_writer"

describe AMQProxy::Metrics do
  it "records published messages, bytes, and normalizes default exchange" do
    metrics = AMQProxy::Metrics.new
    metrics.record_publish("alice", "/", "", 100_u64)
    metrics.record_publish("alice", "/", "", 50_u64)
    metrics.record_publish("bob", "orchestration", "events", 25_u64)

    snap = metrics.published_messages_snapshot
    snap[{user: "alice", vhost: "/", exchange: "(default)"}].should eq 2_u64
    snap[{user: "bob", vhost: "orchestration", exchange: "events"}].should eq 1_u64

    bytes = metrics.published_bytes_snapshot
    bytes[{user: "alice", vhost: "/", exchange: "(default)"}].should eq 150_u64
    bytes[{user: "bob", vhost: "orchestration", exchange: "events"}].should eq 25_u64
  end

  it "records returned unroutable messages" do
    metrics = AMQProxy::Metrics.new
    metrics.record_return("alice", "/", "")
    metrics.record_return("bob", "qa", "missing")

    snap = metrics.returned_messages_snapshot
    snap[{user: "alice", vhost: "/", exchange: "(default)"}].should eq 1_u64
    snap[{user: "bob", vhost: "qa", exchange: "missing"}].should eq 1_u64
  end

  it "records delivered and redelivered messages per user, vhost, and queue" do
    metrics = AMQProxy::Metrics.new
    metrics.record_deliver("worker", "orchestration", "q1", false)
    metrics.record_deliver("worker", "orchestration", "q1", true)

    metrics.delivered_messages_snapshot[{user: "worker", vhost: "orchestration", queue: "q1"}].should eq 2_u64
    metrics.redelivered_messages_snapshot[{user: "worker", vhost: "orchestration", queue: "q1"}].should eq 1_u64
  end

  it "records queue declares and normalizes anonymous queues" do
    metrics = AMQProxy::Metrics.new
    metrics.record_queue_declare("svc", "orchestration", "my_queue_qa")
    metrics.record_queue_declare("svc", "orchestration", "")

    snap = metrics.queue_declares_snapshot
    snap[{user: "svc", vhost: "orchestration", queue: "my_queue_qa"}].should eq 1_u64
    snap[{user: "svc", vhost: "orchestration", queue: "(anonymous)"}].should eq 1_u64
  end

  it "tracks open channels and total channel opens" do
    metrics = AMQProxy::Metrics.new
    metrics.increment_channel("svc", "fixsshxr")
    metrics.increment_channel("svc", "fixsshxr")
    metrics.open_channels_snapshot[{user: "svc", vhost: "fixsshxr"}].should eq 2_i64
    metrics.channel_opens_snapshot[{user: "svc", vhost: "fixsshxr"}].should eq 2_u64

    metrics.decrement_channel("svc", "fixsshxr")
    metrics.open_channels_snapshot[{user: "svc", vhost: "fixsshxr"}].should eq 1_i64
    metrics.channel_opens_snapshot[{user: "svc", vhost: "fixsshxr"}].should eq 2_u64

    metrics.decrement_channel("svc", "fixsshxr")
    metrics.open_channels_snapshot.empty?.should be_true
  end

  it "tracks active consumers and removes zeroed entries" do
    metrics = AMQProxy::Metrics.new
    metrics.increment_consumer("worker", "fixsshxr", "orders")
    metrics.increment_consumer("worker", "fixsshxr", "orders")
    metrics.active_consumers_snapshot[{user: "worker", vhost: "fixsshxr", queue: "orders"}].should eq 2_i64

    metrics.decrement_consumer("worker", "fixsshxr", "orders")
    metrics.active_consumers_snapshot[{user: "worker", vhost: "fixsshxr", queue: "orders"}].should eq 1_i64

    metrics.decrement_consumer("worker", "fixsshxr", "orders")
    metrics.active_consumers_snapshot.empty?.should be_true
  end

  it "ignores decrements for unknown consumers or channels" do
    metrics = AMQProxy::Metrics.new
    metrics.decrement_consumer("ghost", "/", "missing")
    metrics.decrement_channel("ghost", "/")

    metrics.active_consumers_snapshot.empty?.should be_true
    metrics.open_channels_snapshot.empty?.should be_true
  end

  it "does not record metrics when disabled" do
    metrics = AMQProxy::Metrics.new(enabled: false)
    metrics.record_publish("alice", "/", "events", 42_u64)
    metrics.record_deliver("alice", "/", "q1", true)
    metrics.increment_channel("alice", "/")
    metrics.increment_consumer("alice", "/", "q1")

    metrics.published_messages_snapshot.empty?.should be_true
    metrics.delivered_messages_snapshot.empty?.should be_true
    metrics.open_channels_snapshot.empty?.should be_true
    metrics.active_consumers_snapshot.empty?.should be_true
  end

  it "bounds counter cardinality with overflow aggregation" do
    metrics = AMQProxy::Metrics.new(enabled: true, max_series: 2)
    metrics.record_publish("alice", "/", "ex1", 10_u64)
    metrics.record_publish("alice", "/", "ex2", 20_u64)
    metrics.record_publish("alice", "/", "ex3", 30_u64)
    metrics.record_publish("alice", "/", "ex4", 40_u64)
    metrics.record_publish("bob", "/", "ex1", 50_u64)

    pub = metrics.published_messages_snapshot
    pub.size.should eq 4
    pub[{user: "alice", vhost: "/", exchange: "ex1"}].should eq 1_u64
    pub[{user: "alice", vhost: "/", exchange: "ex2"}].should eq 1_u64
    pub[{user: "alice", vhost: "/", exchange: AMQProxy::Metrics::OVERFLOW_LABEL}].should eq 2_u64
    pub[{user: "bob", vhost: "/", exchange: AMQProxy::Metrics::OVERFLOW_LABEL}].should eq 1_u64

    metrics.record_queue_declare("alice", "/", "q1")
    metrics.record_queue_declare("alice", "/", "q2")
    metrics.record_queue_declare("alice", "/", "q3")
    dec = metrics.queue_declares_snapshot
    dec.size.should eq 3
    dec[{user: "alice", vhost: "/", queue: AMQProxy::Metrics::OVERFLOW_LABEL}].should eq 1_u64
  end
end

describe "AMQProxy::Metrics max_series" do
  it "has no limit when it's 0" do
    metrics = AMQProxy::Metrics.new(max_series: 0)
    metrics.record_publish("alice", "/", "orders")
    metrics.published_messages_snapshot.keys.map(&.[:exchange]).should eq ["orders"]
  end

  it "can't be negative" do
    expect_raises(ArgumentError) { AMQProxy::Metrics.new(max_series: -1) }
  end
end

describe PrometheusWriter do
  it "emits TYPE and HELP headers only once per metric name and escapes labels" do
    io = IO::Memory.new
    writer = PrometheusWriter.new(io, "amqproxy")

    writer.write({
      name:   "published_messages_total",
      type:   "counter",
      help:   "Total published messages",
      value:  3_u64,
      labels: {user: "alice", vhost: "/", exchange: "ex\"1\\a\nb"},
    })
    writer.write({
      name:   "published_messages_total",
      type:   "counter",
      help:   "Total published messages",
      value:  5_u64,
      labels: {user: "bob", vhost: "qa", exchange: "orders"},
    })

    out = io.to_s
    out.scan("# TYPE amqproxy_published_messages_total counter").size.should eq 1
    out.scan("# HELP amqproxy_published_messages_total Total published messages").size.should eq 1
    out.should contain(%(exchange="ex\\"1\\\\a\\nb"))
    out.should contain(%(amqproxy_published_messages_total{user="bob", vhost="qa", exchange="orders"} 5))
  end
end
