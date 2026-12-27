require "log"
require "./prometheus_writer"
require "http/server"

module AMQProxy
  class HTTPServer
    Log = ::Log.for(self)

    def initialize(amqproxy : Server, address : String, port : Int32)
      @amqproxy = amqproxy
      @address = address
      @port = port
      @http = HTTP::Server.new do |context|
        case context.request.resource
        when "/metrics"
          metrics(context)
        when "/healthz"
          context.response.content_type = "text/plain"
          context.response.print "OK"
        else
          context.response.respond_with_status(::HTTP::Status::NOT_FOUND)
        end
      end
      bind_tcp
      spawn @http.listen, name: "HTTP Server"
      Log.info { "HTTP server listening on #{@address}:#{@port}" }
    end

    def bind_tcp
      addr = @http.bind_tcp @address, @port
      Log.info { "Bound to #{addr}" }
    end

    def metrics(context)
      # Before the body: a page larger than the response buffer sends the headers while it is written.
      context.response.content_type = "text/plain; version=0.0.4; charset=utf-8"
      writer = PrometheusWriter.new(context.response, "amqproxy")
      writer.write({name:   "identity_info",
                    type:   "gauge",
                    value:  1,
                    help:   "System information",
                    labels: {
                      "#{writer.prefix}_version"  => AMQProxy::VERSION,
                      "#{writer.prefix}_hostname" => System.hostname,
                    }})
      writer.write({name:  "client_connections",
                    value: @amqproxy.client_connections,
                    type:  "gauge",
                    help:  "Number of client connections"})
      writer.write({name:  "upstream_connections",
                    value: @amqproxy.upstream_connections,
                    type:  "gauge",
                    help:  "Number of upstream connections"})

      if @amqproxy.metrics.enabled?
        write_detailed_metrics(writer)
      end
    end

    private def write_detailed_metrics(writer : PrometheusWriter) : Nil
      @amqproxy.client_connections_by_user.each do |labels, value|
        writer.write({name:   "user_client_connections",
                      value:  value,
                      type:   "gauge",
                      help:   "Number of client connections by user and vhost",
                      labels: labels})
      end

      @amqproxy.upstream_connections_by_user.each do |labels, value|
        writer.write({name:   "user_upstream_connections",
                      value:  value,
                      type:   "gauge",
                      help:   "Number of upstream connections by user and vhost",
                      labels: labels})
      end

      @amqproxy.metrics.open_channels_snapshot.each do |labels, value|
        writer.write({name:   "open_channels",
                      value:  value,
                      type:   "gauge",
                      help:   "Number of open client channels by user and vhost",
                      labels: labels})
      end

      @amqproxy.metrics.channel_opens_snapshot.each do |labels, value|
        writer.write({name:   "channel_opens_total",
                      value:  value,
                      type:   "counter",
                      help:   "Total number of channels opened by user and vhost",
                      labels: labels})
      end

      @amqproxy.metrics.published_messages_snapshot.each do |labels, value|
        writer.write({name:   "published_messages_total",
                      value:  value,
                      type:   "counter",
                      help:   "Total number of messages published by user, vhost, and exchange",
                      labels: labels})
      end

      @amqproxy.metrics.published_bytes_snapshot.each do |labels, value|
        writer.write({name:   "published_bytes_total",
                      value:  value,
                      type:   "counter",
                      help:   "Total payload bytes published by user, vhost, and exchange",
                      labels: labels})
      end

      @amqproxy.metrics.published_to_queue_snapshot.each do |labels, value|
        writer.write({name:   "published_to_queue_total",
                      value:  value,
                      type:   "counter",
                      help:   "Total number of messages published straight to a queue, through the default exchange, by user, vhost, and queue",
                      labels: labels})
      end

      @amqproxy.metrics.returned_messages_snapshot.each do |labels, value|
        writer.write({name:   "returned_messages_total",
                      value:  value,
                      type:   "counter",
                      help:   "Total number of unroutable mandatory messages returned by user, vhost, and exchange",
                      labels: labels})
      end

      @amqproxy.metrics.delivered_messages_snapshot.each do |labels, value|
        writer.write({name:   "delivered_messages_total",
                      value:  value,
                      type:   "counter",
                      help:   "Total number of messages delivered to consumers by user, vhost, and queue",
                      labels: labels})
      end

      @amqproxy.metrics.redelivered_messages_snapshot.each do |labels, value|
        writer.write({name:   "redelivered_messages_total",
                      value:  value,
                      type:   "counter",
                      help:   "Total number of redelivered messages by user, vhost, and queue",
                      labels: labels})
      end

      @amqproxy.metrics.empty_gets_snapshot.each do |labels, value|
        writer.write({name:   "empty_gets_total",
                      value:  value,
                      type:   "counter",
                      help:   "Total number of basic.get calls that found the queue empty by user, vhost, and queue",
                      labels: labels})
      end

      @amqproxy.metrics.queue_declares_snapshot.each do |labels, value|
        writer.write({name:   "queue_declares_total",
                      value:  value,
                      type:   "counter",
                      help:   "Total number of queue.declare calls by user, vhost, and queue",
                      labels: labels})
      end

      @amqproxy.metrics.exchange_declares_snapshot.each do |labels, value|
        writer.write({name:   "exchange_declares_total",
                      value:  value,
                      type:   "counter",
                      help:   "Total number of exchange.declare calls by user, vhost, and exchange",
                      labels: labels})
      end

      @amqproxy.metrics.active_consumers_snapshot.each do |labels, value|
        writer.write({name:   "active_consumers",
                      value:  value,
                      type:   "gauge",
                      help:   "Number of active consumers by user, vhost, and queue",
                      labels: labels})
      end
    end

    def close
      @http.try &.close
    end
  end
end
