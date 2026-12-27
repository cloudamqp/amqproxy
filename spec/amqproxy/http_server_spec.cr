require "../spec_helper"
require "../../src/amqproxy/http_server"
require "http/client"
require "log/spec"

base_addr = "http://localhost:15673"

describe AMQProxy::HTTPServer do
  it "GET /healthz returns 200" do
    with_http_server do
      response = HTTP::Client.get("#{base_addr}/healthz")
      response.status_code.should eq 200
    end
  end

  it "GET /metrics returns 200" do
    with_http_server do
      response = HTTP::Client.get("#{base_addr}/metrics")
      response.status_code.should eq 200
    end
  end

  it "GET /metrics returns correct metrics" do
    with_http_server do |_http, _amqproxy, proxy_url|
      AMQP::Client.start(proxy_url) do |conn|
        _ch = conn.channel
        response = HTTP::Client.get("#{base_addr}/metrics")
        response.body.split("\n").each do |line|
          if line.starts_with?("amqproxy_client_connections")
            line.should eq "amqproxy_client_connections 1"
          elsif line.starts_with?("amqproxy_upstream_connections")
            line.should eq "amqproxy_upstream_connections 1"
          end
        end
      end
    end
  end

  it "GET /metrics omits detailed labels when detailed metrics are disabled" do
    with_http_server(detailed_metrics: false) do |_http, _amqproxy, proxy_url|
      AMQP::Client.start(proxy_url) do |conn|
        ch = conn.channel
        q = ch.queue("metrics_disabled_queue", auto_delete: true)
        q.publish_confirm("hello")
        body = HTTP::Client.get("#{base_addr}/metrics").body
        body.should contain("amqproxy_client_connections 1")
        body.should_not contain("amqproxy_user_client_connections{")
        body.should_not contain("amqproxy_published_messages_total{")
        body.should_not contain("metrics_disabled_queue")
      end
    end
  end

  it "GET /metrics exposes publish, deliver, and active consumer metrics" do
    with_http_server(detailed_metrics: true) do |_http, _amqproxy, proxy_url|
      AMQP::Client.start(proxy_url) do |conn|
        ch = conn.channel
        q = ch.queue("metrics_test_queue", auto_delete: true)
        done = Channel(Nil).new
        q.subscribe(no_ack: true) { |_msg| done.send(nil) }
        q.publish_confirm("hello")
        done.receive

        response = HTTP::Client.get("#{base_addr}/metrics")
        body = response.body
        body.should contain("amqproxy_user_client_connections{")
        body.should contain("amqproxy_user_upstream_connections{")
        body.should contain("amqproxy_open_channels{")
        body.should contain("amqproxy_channel_opens_total{")
        body.should contain("amqproxy_published_messages_total{")
        body.should contain("amqproxy_published_bytes_total{")
        body.should contain("exchange=\"(default)\"")
        body.should contain("amqproxy_delivered_messages_total{")
        body.should contain("amqproxy_queue_declares_total{")
        body.should contain("queue=\"metrics_test_queue\"")
        body.should contain("amqproxy_active_consumers{")
      end

      # Wait until disconnect cleanup removes active gauges
      cleaned = wait_until do
        body = HTTP::Client.get("#{base_addr}/metrics").body
        !body.includes?("amqproxy_open_channels{") && !body.includes?("amqproxy_active_consumers{")
      end
      cleaned.should be_true
    end
  end

  it "GET /metrics serves a page larger than the response buffer without error" do
    with_http_server(detailed_metrics: true) do |_http, amqproxy, _proxy_url|
      1_000.times { |i| amqproxy.metrics.record_publish("alice", "/", "exchange-#{i}") }
      Log.capture("http.server", :error) do |logs|
        response = HTTP::Client.get("#{base_addr}/metrics")
        response.status_code.should eq 200
        response.headers["Content-Type"].should start_with("text/plain")
        response.body.bytesize.should be > 32_768
        response.body.should contain(%(amqproxy_published_messages_total{user="alice", vhost="/", exchange="exchange-999"} 1))
        logs.empty
      end
    end
  end

  it "GET /metrics does not count passive queue declares" do
    with_http_server(detailed_metrics: true) do |_http, _amqproxy, proxy_url|
      AMQP::Client.start(proxy_url) do |conn|
        ch = conn.channel
        ch.queue_declare("metrics_passive_queue", exclusive: true)
        ch.queue_declare("metrics_passive_queue", passive: true)
        body = HTTP::Client.get("#{base_addr}/metrics").body
        body.should match(/^amqproxy_queue_declares_total\{.*queue="metrics_passive_queue"\} 1$/m)
      end
    end
  end

  it "GET /metrics names the queue of a publish to the default exchange" do
    with_http_server(detailed_metrics: true) do |_http, _amqproxy, proxy_url|
      AMQP::Client.start(proxy_url) do |conn|
        ch = conn.channel
        ch.queue_declare("metrics_direct_queue", exclusive: true)
        ch.queue_declare("metrics_other_queue", exclusive: true)
        2.times { ch.basic_publish_confirm("hello", "", "metrics_direct_queue") }
        ch.basic_publish_confirm("hello", "", "amq.gen-not-a-queue")
        ch.basic_publish_confirm("hello", "amq.fanout", "metrics_other_queue")

        body = HTTP::Client.get("#{base_addr}/metrics").body
        body.should match(/^amqproxy_published_to_queue_total\{.*queue="metrics_direct_queue"\} 2$/m)
        body.scan(/^amqproxy_published_to_queue_total\{/m).size.should eq 1
        body.should match(/^amqproxy_published_messages_total\{.*exchange="\(default\)"\} 3$/m)
        body.should match(/^amqproxy_published_messages_total\{.*exchange="amq.fanout"\} 1$/m)
      end
    end
  end

  it "GET /metrics leaves out users the upstream server hasn't accepted" do
    with_http_server(detailed_metrics: true) do |_http, _amqproxy, proxy_url|
      uri = URI.parse(proxy_url)
      uri.user = "nobody"
      uri.password = "wrong"
      AMQP::Client.start(uri.to_s) do |_conn|
        body = HTTP::Client.get("#{base_addr}/metrics").body
        body.should contain("amqproxy_client_connections 1")
        body.should_not contain("nobody")
      end
    end
  end

  it "GET /metrics tells who polls an empty queue" do
    with_http_server(detailed_metrics: true) do |_http, _amqproxy, proxy_url|
      AMQP::Client.start(proxy_url) do |conn|
        ch = conn.channel
        ch.queue_declare("metrics_quiet_queue", exclusive: true)
        ch.queue_declare("metrics_last_declared_queue", exclusive: true)
        3.times { ch.basic_get("metrics_quiet_queue").should be_nil }

        body = ""
        counted = wait_until do
          body = HTTP::Client.get("#{base_addr}/metrics").body
          body.matches?(/^amqproxy_empty_gets_total\{.*queue="metrics_quiet_queue"\} 3$/m)
        end
        counted.should be_true
        body.scan(/^amqproxy_empty_gets_total\{/m).size.should eq 1
        body.should_not contain("amqproxy_delivered_messages_total{")
      end
    end
  end

  it "GET /metrics counts exchange declares, not the passive ones" do
    with_http_server(detailed_metrics: true) do |_http, _amqproxy, proxy_url|
      AMQP::Client.start(proxy_url) do |conn|
        ch = conn.channel
        ch.exchange_declare("metrics_exchange", "topic", auto_delete: true, durable: false)
        ch.exchange_declare("metrics_exchange", "topic", passive: true)
        ch.exchange_delete("metrics_exchange")

        body = HTTP::Client.get("#{base_addr}/metrics").body
        body.should match(/^amqproxy_exchange_declares_total\{.*exchange="metrics_exchange"\} 1$/m)
      end
    end
  end

  it "GET /metrics tracks basic.get deliveries and redeliveries" do
    with_http_server(detailed_metrics: true) do |_http, _amqproxy, proxy_url|
      AMQP::Client.start(proxy_url) do |conn|
        ch = conn.channel
        q = ch.queue("metrics_get_queue", auto_delete: true)
        q.get(no_ack: true).should be_nil
        q.publish_confirm("world")
        msg = q.get(no_ack: false)
        msg.should_not be_nil
        msg.try &.nack(requeue: true)
        redelivered = q.get(no_ack: true)
        redelivered.should_not be_nil
        redelivered.try(&.redelivered).should be_true

        body = HTTP::Client.get("#{base_addr}/metrics").body
        body.should contain("amqproxy_delivered_messages_total{")
        body.should contain("amqproxy_redelivered_messages_total{")
        body.should contain("queue=\"metrics_get_queue\"")
      end
    end
  end
end
