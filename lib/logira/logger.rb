# frozen_string_literal: true

require 'json'
require 'net/http'
require 'openssl'
require 'socket'
require 'timeout'
require_relative 'log_entry'
require_relative 'log_level'

module Logira
  class Logger
    # Hard ceiling on in-memory queue depth.
    MAX_QUEUE_SIZE    = 10_000
    # An entry that fails this many times is permanently dropped (5 total attempts).
    MAX_ENTRY_RETRIES = 5
    # Messages exceeding this byte count are truncated before enqueueing.
    MAX_MESSAGE_BYTES = 65_536
    # Metadata serialized JSON exceeding this byte count is rejected.
    MAX_METADATA_BYTES = 65_536
    # trace_id values exceeding this character count are rejected.
    MAX_TRACE_ID_LENGTH = 512
    # Custom level strings exceeding this character count are rejected.
    MAX_LEVEL_LENGTH = 64
    # service and environment strings exceeding these character counts are rejected.
    MAX_SERVICE_LENGTH     = 256
    MAX_ENVIRONMENT_LENGTH = 256
    # Maximum seconds to wait for the flush thread to exit gracefully before force-killing.
    SHUTDOWN_THREAD_TIMEOUT = 15
    # Maximum wall-clock seconds the shutdown drain loop may run before giving up.
    # Prevents indefinitely long process exits when the queue is large and the network is slow.
    DRAIN_TIMEOUT = 30

    # Socket/transport errors that mean the connection itself is broken.
    # Clean HTTP errors (4xx, 5xx RuntimeError) are excluded — a healthy TCP
    # connection does not need to be torn down just because the server returned
    # a non-2xx status.
    TRANSPORT_ERRORS = [
      EOFError, Errno::ECONNREFUSED, Errno::ECONNRESET, Errno::EHOSTUNREACH,
      Errno::EPIPE, Errno::ETIMEDOUT, Timeout::Error,
      Net::OpenTimeout, Net::ReadTimeout,
      Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Net::ProtocolError,
      OpenSSL::SSL::SSLError, SocketError
    ].freeze

    # endpoint must be the base URL without a /v1 suffix, e.g. 'https://api.logirasdk.com'.
    # If /v1 is included it is stripped automatically.
    def initialize(api_key:, endpoint: ENV.fetch('LOGIRA_ENDPOINT', 'https://api.logirasdk.com'), batch_size: 20,
                   flush_interval: 5, service: nil, environment: nil)
      raise ArgumentError, 'endpoint must not be nil'          if endpoint.nil?
      raise ArgumentError, 'api_key must not be nil, empty, or blank' if api_key.nil? || api_key.to_s.strip.empty?
      raise ArgumentError, 'batch_size must be an Integer between 1 and 100' unless batch_size.is_a?(Integer) && (1..100).cover?(batch_size)
      raise ArgumentError, 'flush_interval must be positive'      unless flush_interval.is_a?(Numeric) && flush_interval > 0

      svc_str = service&.to_s&.strip
      svc_str = nil if svc_str&.empty?
      if svc_str && svc_str.length > MAX_SERVICE_LENGTH
        raise ArgumentError, "service must not exceed #{MAX_SERVICE_LENGTH} characters"
      end

      env_input = environment || [ENV['APP_ENV'], ENV['RACK_ENV'], ENV['RAILS_ENV']].find { |e| e && !e.strip.empty? }
      env_str   = env_input&.to_s&.strip
      env_str   = nil if env_str&.empty?
      if env_str && env_str.length > MAX_ENVIRONMENT_LENGTH
        raise ArgumentError, "environment must not exceed #{MAX_ENVIRONMENT_LENGTH} characters"
      end

      @api_key        = api_key.to_s.freeze
      @batch_size     = batch_size
      @flush_interval = flush_interval
      @service        = svc_str&.freeze
      @environment    = env_str&.freeze

      base = endpoint.chomp('/').sub(%r{/v1\z}, '')
      begin
        @uri = URI("#{base}/v1/logs/batch")
      rescue URI::InvalidURIError => e
        raise ArgumentError, "logira-sdk: invalid endpoint '#{sanitize_endpoint(endpoint)}': #{e.message}"
      end
      if @uri.host.nil? || @uri.host.empty?
        raise ArgumentError, "logira-sdk: endpoint '#{sanitize_endpoint(endpoint)}' has no host (relative URIs are not supported)"
      end
      unless %w[http https].include?(@uri.scheme)
        raise ArgumentError, "logira-sdk: endpoint scheme must be http or https, got '#{@uri.scheme}'"
      end

      begin
        @hostname = Socket.gethostname.freeze
      rescue StandardError
        @hostname = nil
      end

      @queue       = []
      @mutex       = Mutex.new
      # Serializes send_batch calls and all @http access so that shutdown's
      # connection teardown never races with an in-progress HTTP request.
      @flush_mutex = Mutex.new
      # Used to wake the flush thread immediately when shutdown is called,
      # avoiding a full flush_interval wait. @stop_flag is set + CV is signaled
      # atomically under @stop_mutex so the thread never misses a signal that
      # arrives before it has entered wait.
      @stop_cv     = ConditionVariable.new
      @stop_mutex  = Mutex.new
      @stop_flag   = false
      @shutdown    = false
      @flushing    = false
      @http        = nil

      @flush_thread = Thread.new do
        Thread.current.abort_on_exception = false
        loop do
          @stop_mutex.synchronize { @stop_cv.wait(@stop_mutex, @flush_interval) unless @stop_flag }
          break if @mutex.synchronize { @shutdown }
          begin
            flush
          rescue StandardError => e
            Kernel.warn "[logira-sdk] flush thread error: #{e.class}: #{e.message}"
          rescue SignalException, SystemExit
            raise
          end
        end
      end

      Logira.register(self)
    end

    def info(message, metadata = nil, trace_id: nil);  enqueue(LogLevel::INFO,  message, metadata, trace_id: trace_id); end
    def warn(message, metadata = nil, trace_id: nil);  enqueue(LogLevel::WARN,  message, metadata, trace_id: trace_id); end
    def error(message, metadata = nil, trace_id: nil); enqueue(LogLevel::ERROR, message, metadata, trace_id: trace_id); end
    def debug(message, metadata = nil, trace_id: nil); enqueue(LogLevel::DEBUG, message, metadata, trace_id: trace_id); end

    def custom(level, message, metadata = nil, trace_id: nil)
      enqueue(level, message, metadata, trace_id: trace_id)
    end

    # Public flush: sends the next batch of queued entries. No-op after shutdown.
    def flush
      flush_once(draining: false)
    end

    def shutdown
      @mutex.synchronize do
        return if @shutdown
        @shutdown = true
      end
      # Set @stop_flag and signal atomically under @stop_mutex so the thread
      # never misses the wakeup even if it hasn't entered wait yet.
      @stop_mutex.synchronize { @stop_flag = true; @stop_cv.signal }
      unless @flush_thread.nil? || @flush_thread.join(SHUTDOWN_THREAD_TIMEOUT)
        @flush_thread.kill
        @flush_thread.join(2)
        Kernel.warn "[logira-sdk] flush thread did not stop within #{SHUTDOWN_THREAD_TIMEOUT} s; force-killed"
      end
      # Unconditionally clear @flushing: the thread may have been killed mid-flush
      # before its ensure block ran, leaving @flushing stuck at true.
      @mutex.synchronize { @flushing = false }
      # Drain the remaining queue in @batch_size chunks.
      # no_progress counts consecutive non-advancing iterations. After any
      # successful batch it resets to 1 (not 0) so that one further failure
      # immediately breaks the loop — bounding drain time under alternating
      # success/failure network conditions. DRAIN_TIMEOUT caps total wall-clock
      # drain time to prevent indefinitely long process exits when the queue is
      # large and the network is slow.
      no_progress  = 0
      drain_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + DRAIN_TIMEOUT
      loop do
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= drain_deadline
        size_before = @mutex.synchronize { @queue.size }
        break if size_before == 0
        flush_once(draining: true)
        size_after = @mutex.synchronize { @queue.size }
        if size_after >= size_before
          no_progress += 1
          break if no_progress >= 2
        else
          # Reset to 1 (not 0): one further failure immediately breaks the loop,
          # bounding drain time under alternating success/failure network conditions.
          no_progress = 1
        end
      end
      remaining = @mutex.synchronize { @queue.size }
      if remaining > 0
        Kernel.warn "[logira-sdk] shutdown drain stopped with #{remaining} entries unsent (timeout or network failure)"
      end
      # Acquire @flush_mutex to ensure no send_batch is in progress before
      # tearing down the HTTP connection.
      @flush_mutex.synchronize do
        begin
          @http&.finish
        rescue StandardError
          nil
        end
        @http = nil
      end
      Logira.deregister(self)
    end

    private

    # Core flush implementation. draining: true bypasses the @shutdown guard so
    # the shutdown drain loop can flush remaining entries after @shutdown is set.
    def flush_once(draining: false)
      acquired = false
      batch = @mutex.synchronize do
        return if (@shutdown && !draining) || @queue.empty? || @flushing
        @flushing = true
        acquired  = true
        @queue.slice!(0, @batch_size)
      end

      @flush_mutex.synchronize { send_batch(batch) }
    rescue StandardError => e
      dropped_warn = nil
      overflow     = nil

      @mutex.synchronize do
        batch.each(&:increment_retries!)
        to_requeue    = batch.reject { |entry| entry.retries >= MAX_ENTRY_RETRIES }
        dropped_count = batch.size - to_requeue.size
        if dropped_count > 0
          noun         = dropped_count == 1 ? 'entry' : 'entries'
          dropped_warn = "[logira-sdk] #{dropped_count} log #{noun} permanently dropped after #{MAX_ENTRY_RETRIES} failed attempts"
        end
        @queue.unshift(*to_requeue) unless to_requeue.empty?
        excess = @queue.size - MAX_QUEUE_SIZE
        if excess > 0
          @queue.pop(excess)
          overflow = excess
        end
      end

      Kernel.warn dropped_warn if dropped_warn
      Kernel.warn "[logira-sdk] re-queue exceeded capacity, #{overflow} newest entries dropped" if overflow
      Kernel.warn "[logira-sdk] #{e.class}: #{e.message}"
    ensure
      @mutex.synchronize { @flushing = false } if acquired
    end

    def enqueue(level, message, metadata, trace_id: nil)
      raise ArgumentError, 'level must not be nil or empty' if level.nil? || level.to_s.strip.empty?
      raise ArgumentError, 'metadata must be a Hash'        unless metadata.nil? || metadata.is_a?(Hash)

      level   = level.to_s.strip.downcase
      if level.length > MAX_LEVEL_LENGTH
        raise ArgumentError, "level must not exceed #{MAX_LEVEL_LENGTH} characters"
      end
      message = message.to_s
      raise ArgumentError, 'message must not be nil or empty' if message.empty?
      if !trace_id.nil? && trace_id.to_s.length > MAX_TRACE_ID_LENGTH
        raise ArgumentError, "trace_id must not exceed #{MAX_TRACE_ID_LENGTH} characters"
      end
      if message.bytesize > MAX_MESSAGE_BYTES
        # byteslice may cut in the middle of a multi-byte UTF-8 sequence; scrub
        # with an empty replacement to remove (not replace) the broken tail so
        # the result is always valid UTF-8 AND stays within MAX_MESSAGE_BYTES.
        message = message.byteslice(0, MAX_MESSAGE_BYTES).scrub('')
        Kernel.warn "[logira-sdk] message exceeded #{MAX_MESSAGE_BYTES} bytes and was truncated to #{message.bytesize} bytes"
      end

      unless metadata.nil?
        begin
          meta_json = JSON.generate(metadata)
        rescue TypeError, JSON::GeneratorError => e
          raise ArgumentError, "metadata contains non-JSON-serializable values: #{e.message}"
        end
        if meta_json.bytesize > MAX_METADATA_BYTES
          raise ArgumentError, "metadata serializes to #{meta_json.bytesize} bytes, exceeding the #{MAX_METADATA_BYTES}-byte limit"
        end
      end

      should_flush = false
      dropped      = false

      @mutex.synchronize do
        return if @shutdown  # discard entries that arrive after shutdown
        if @queue.size >= MAX_QUEUE_SIZE
          @queue.shift
          dropped = true
        end
        @queue << LogEntry.new(
          level:       level,
          message:     message,
          metadata:    metadata,
          environment: @environment,
          service:     @service,
          hostname:    @hostname,
          trace_id:    trace_id
        )
        should_flush = !@flushing && @queue.size >= @batch_size
      end

      # Emit warnings outside the mutex to avoid blocking other threads if
      # $stderr is backed by a slow or mutex-protected IO.
      Kernel.warn "[logira-sdk] queue at capacity (#{MAX_QUEUE_SIZE}), oldest entry dropped" if dropped
      flush if should_flush
    end

    def connection
      return @http if @http&.started?
      # Finish the stale connection before creating a new one to avoid leaking
      # the underlying socket when the server closes a persistent connection.
      begin
        @http&.finish
      rescue StandardError
        nil
      end
      http                    = Net::HTTP.new(@uri.host, @uri.port)
      http.use_ssl            = @uri.scheme == 'https'
      http.verify_mode        = OpenSSL::SSL::VERIFY_PEER
      http.open_timeout       = 10
      http.read_timeout       = 10
      http.write_timeout      = 10
      http.keep_alive_timeout = 30
      http.start
      @http = http
    end

    def sanitize_endpoint(ep)
      uri = URI(ep.to_s)
      uri.userinfo = nil
      uri.to_s
    rescue StandardError
      ep.to_s.gsub(%r{(//)[^@/]+@}, '\1')
    end

    def send_batch(batch)
      # Remove entries whose metadata became non-serializable since enqueue
      # (possible via shallow-dup mutation of nested objects). These are dropped
      # rather than re-queued because the error is unrecoverable.
      valid_hashes = []
      batch.reject! do |entry|
        begin
          h = entry.to_h
          JSON.generate(h)  # validate before committing to the request body
          valid_hashes << h
          false  # keep in batch for re-queue if the HTTP call later fails
        rescue TypeError, JSON::GeneratorError => e
          Kernel.warn "[logira-sdk] entry dropped: metadata serialization error: #{e.message}"
          true   # remove so it is not re-queued on HTTP failure
        end
      end

      return if valid_hashes.empty?

      request                 = Net::HTTP::Post.new(@uri.request_uri)
      request['Content-Type'] = 'application/json'
      request['x-api-key']    = @api_key
      request.body            = JSON.generate({ logs: valid_hashes })

      response = connection.request(request)

      # 429 Too Many Requests is a transient rate-limit response — re-queue by
      # raising so flush_once retries up to MAX_ENTRY_RETRIES, same as 5xx.
      # Other 4xx errors are permanent (wrong key, malformed payload, etc.) and
      # are dropped immediately since retrying will never succeed.
      code = response.code.to_i
      if (400..499).cover?(code) && code != 429
        Kernel.warn "[logira-sdk] HTTP #{code} — batch of #{valid_hashes.size} dropped (client error)"
        return
      end

      # Scrub the body before including it in the error message: a malicious or
      # misconfigured server could inject control characters or oversized content
      # into stderr via Kernel.warn in flush_once's rescue clause.
      raise "HTTP #{code}: #{response.body.to_s.scrub('')[0, 200]}" unless response.is_a?(Net::HTTPSuccess)
    rescue *TRANSPORT_ERRORS
      # Only close the connection for socket/transport failures. A clean HTTP
      # 5xx RuntimeError leaves the TCP connection in a healthy state.
      begin
        @http&.finish
      rescue StandardError
        nil
      end
      @http = nil
      raise
    end
  end
end
