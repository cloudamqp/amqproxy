class PrometheusWriter
  alias MetricValue = UInt16 | Int32 | UInt32 | UInt64 | Int64 | Float64
  alias MetricLabels = Hash(String, String) |
                       NamedTuple(name: String) |
                       NamedTuple(channel: String) |
                       NamedTuple(id: String) |
                       NamedTuple(queue: String, vhost: String) |
                       NamedTuple(user: String, vhost: String) |
                       NamedTuple(user: String, vhost: String, exchange: String) |
                       NamedTuple(user: String, vhost: String, queue: String)
  alias Metric = NamedTuple(name: String, value: MetricValue) |
                 NamedTuple(name: String, value: MetricValue, labels: MetricLabels) |
                 NamedTuple(name: String, value: MetricValue, help: String) |
                 NamedTuple(name: String, value: MetricValue, type: String, help: String) |
                 NamedTuple(name: String, value: MetricValue, help: String, labels: MetricLabels) |
                 NamedTuple(name: String, value: MetricValue, type: String, help: String, labels: MetricLabels)

  getter prefix

  def initialize(@io : IO, @prefix : String)
    # Prometheus requires # TYPE and # HELP lines at most once per metric family.
    @written_headers = Set(String).new
  end

  # Escapes label values according to the Prometheus text exposition format.
  private def write_escaped(io, value : String)
    value.each_char do |char|
      case char
      when '\\' then io << "\\\\"
      when '"'  then io << "\\\""
      when '\n' then io << "\\n"
      else           io << char
      end
    end
  end

  private def write_labels(io, labels)
    first = true
    io << "{"
    labels.each do |k, v|
      io << ", " unless first
      io << k << "=\""
      write_escaped(io, v)
      io << "\""
      first = false
    end
    io << "}"
  end

  def write(m : Metric)
    return if m[:value].nil?
    io = @io
    name = "#{@prefix}_#{m[:name]}"
    unless @written_headers.includes?(name)
      has_header = false
      if t = m[:type]?
        io << "# TYPE " << name << " " << t << "\n"
        has_header = true
      end
      if h = m[:help]?
        io << "# HELP " << name << " " << h << "\n"
        has_header = true
      end
      @written_headers << name if has_header
    end
    io << name
    if l = m[:labels]?
      write_labels(io, l)
    end
    io << " " << m[:value] << "\n"
  end
end
