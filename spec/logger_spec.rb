# frozen_string_literal: true
require_relative '../lib/logira'

# Test subclass: captures sent batches and can simulate network failures.
# Overrides private +send_batch+ — no real HTTP calls are made.
class TestLogger < Logira::Logger
  attr_reader :sent_batches

  def initialize(**kwargs)
    @sent_batches = []
    @next_error   = nil
    super
  end

  # Call before flush to make the next send_batch raise +error+.
  def simulate_error(error)
    @next_error = error
  end

  private

  def send_batch(batch)
    if @next_error
      err, @next_error = @next_error, nil
      raise err
    end
    @sent_batches << batch.dup
  end
end

# ---------------------------------------------------------------------------
RSpec.describe Logira::Logger do
  let(:api_key) { "lgr_sandbox_#{'a' * 64}" }
  # Large batch_size + long flush_interval so tests control flushing manually.
  let(:logger)  { TestLogger.new(api_key: api_key, batch_size: 10, flush_interval: 60) }

  after { logger.shutdown rescue nil }

  # ---------------------------------------------------------------------------
  describe '#initialize' do
    it 'raises on nil api_key' do
      expect { TestLogger.new(api_key: nil) }.to raise_error(ArgumentError, /api_key/)
    end

    it 'raises on blank api_key' do
      expect { TestLogger.new(api_key: '   ') }.to raise_error(ArgumentError, /blank/)
    end

    it 'raises on nil endpoint' do
      expect { TestLogger.new(api_key: api_key, endpoint: nil) }.to raise_error(ArgumentError, /endpoint/)
    end

    it 'raises when batch_size is 0' do
      expect { TestLogger.new(api_key: api_key, batch_size: 0) }.to raise_error(ArgumentError, /batch_size/)
    end

    it 'raises when batch_size exceeds 100' do
      expect { TestLogger.new(api_key: api_key, batch_size: 101) }.to raise_error(ArgumentError, /batch_size/)
    end

    it 'raises when batch_size is a Float' do
      expect { TestLogger.new(api_key: api_key, batch_size: 1.5) }.to raise_error(ArgumentError, /batch_size/)
    end

    it 'raises when batch_size is a Rational' do
      expect { TestLogger.new(api_key: api_key, batch_size: Rational(3, 2)) }.to raise_error(ArgumentError, /batch_size/)
    end

    it 'raises when flush_interval is zero' do
      expect { TestLogger.new(api_key: api_key, flush_interval: 0) }.to raise_error(ArgumentError, /flush_interval/)
    end

    it 'raises when flush_interval is negative' do
      expect { TestLogger.new(api_key: api_key, flush_interval: -1) }.to raise_error(ArgumentError, /flush_interval/)
    end

    it 'strips a trailing /v1 suffix from the endpoint' do
      begin
        l = TestLogger.new(api_key: api_key, endpoint: 'https://api.logirasdk.com/v1')
        expect(l.instance_variable_get(:@uri).to_s).to eq('https://api.logirasdk.com/v1/logs/batch')
      ensure
        l&.shutdown rescue nil
      end
    end

    it 'raises when endpoint scheme is not http or https' do
      expect { TestLogger.new(api_key: api_key, endpoint: 'ftp://logs.example.com') }
        .to raise_error(ArgumentError, /scheme must be http or https/)
    end

    it 'accepts an http endpoint' do
      begin
        l = TestLogger.new(api_key: api_key, endpoint: 'http://localhost:3000')
        expect(l.instance_variable_get(:@uri).scheme).to eq('http')
      ensure
        l&.shutdown rescue nil
      end
    end

    it 'raises when service exceeds MAX_SERVICE_LENGTH' do
      long_svc = 'x' * (Logira::Logger::MAX_SERVICE_LENGTH + 1)
      expect { TestLogger.new(api_key: api_key, service: long_svc) }
        .to raise_error(ArgumentError, /service/)
    end

    it 'raises when environment exceeds MAX_ENVIRONMENT_LENGTH' do
      long_env = 'e' * (Logira::Logger::MAX_ENVIRONMENT_LENGTH + 1)
      expect { TestLogger.new(api_key: api_key, environment: long_env) }
        .to raise_error(ArgumentError, /environment/)
    end

    it 'strips surrounding whitespace from service and environment' do
      begin
        l = TestLogger.new(api_key: api_key, service: '  api  ', environment: '  production  ')
        expect(l.instance_variable_get(:@service)).to eq('api')
        expect(l.instance_variable_get(:@environment)).to eq('production')
      ensure
        l&.shutdown rescue nil
      end
    end

    it 'propagates service and environment to log entries' do
      begin
        l = TestLogger.new(api_key: api_key, service: 'worker', environment: 'staging',
                           batch_size: 10, flush_interval: 60)
        l.info('test')
        l.flush
        entry = l.sent_batches.flatten.first
        expect(entry.service).to eq('worker')
        expect(entry.environment).to eq('staging')
      ensure
        l&.shutdown rescue nil
      end
    end

    it 'freezes the stored api_key' do
      expect(logger.instance_variable_get(:@api_key)).to be_frozen
    end

    it 'freezes the stored hostname' do
      h = logger.instance_variable_get(:@hostname)
      expect(h).to be_frozen if h
    end

    it 'freezes the stored service when non-nil' do
      begin
        l = TestLogger.new(api_key: api_key, service: 'worker')
        expect(l.instance_variable_get(:@service)).to be_frozen
      ensure
        l&.shutdown rescue nil
      end
    end

    it 'freezes the stored environment when non-nil' do
      begin
        l = TestLogger.new(api_key: api_key, environment: 'production')
        expect(l.instance_variable_get(:@environment)).to be_frozen
      ensure
        l&.shutdown rescue nil
      end
    end

    it 'normalizes blank service to nil' do
      begin
        l = TestLogger.new(api_key: api_key, service: '   ')
        expect(l.instance_variable_get(:@service)).to be_nil
      ensure
        l&.shutdown rescue nil
      end
    end

    it 'normalizes blank environment to nil' do
      begin
        l = TestLogger.new(api_key: api_key, environment: '')
        expect(l.instance_variable_get(:@environment)).to be_nil
      ensure
        l&.shutdown rescue nil
      end
    end

    it 'ignores empty-string env var fallbacks for environment' do
      begin
        orig = ENV['RACK_ENV']
        ENV['RACK_ENV'] = ''
        l = TestLogger.new(api_key: api_key)
        expect(l.instance_variable_get(:@environment)).to be_nil
      ensure
        ENV['RACK_ENV'] = orig
        l&.shutdown rescue nil
      end
    end

    it 'stores flush_interval as an instance variable' do
      begin
        l = TestLogger.new(api_key: api_key, flush_interval: 7)
        expect(l.instance_variable_get(:@flush_interval)).to eq(7)
      ensure
        l&.shutdown rescue nil
      end
    end
  end

  # ---------------------------------------------------------------------------
  describe 'named log helpers' do
    %w[info warn error debug].each do |lvl|
      it "enqueues a #{lvl} entry with the correct level" do
        logger.public_send(lvl, "#{lvl} message")
        logger.flush
        entry = logger.sent_batches.flatten.first
        expect(entry.level).to eq(lvl)
        expect(entry.message).to eq("#{lvl} message")
      end
    end

    it 'passes metadata and trace_id through' do
      logger.info('msg', { key: 'value' }, trace_id: 'tid-1')
      logger.flush
      entry = logger.sent_batches.flatten.first
      expect(entry.metadata).to eq({ key: 'value' })
      expect(entry.trace_id).to eq('tid-1')
    end
  end

  # ---------------------------------------------------------------------------
  describe '#custom' do
    it 'accepts an arbitrary level string' do
      logger.custom('critical', 'boom')
      logger.flush
      expect(logger.sent_batches.flatten.first.level).to eq('critical')
    end

    it 'normalizes level to lowercase' do
      logger.custom('ERROR', 'oops')
      logger.flush
      expect(logger.sent_batches.flatten.first.level).to eq('error')
    end

    it 'strips surrounding whitespace from level' do
      logger.custom('  WARN  ', 'trim me')
      logger.flush
      expect(logger.sent_batches.flatten.first.level).to eq('warn')
    end

    it 'raises ArgumentError on nil level' do
      expect { logger.custom(nil, 'msg') }.to raise_error(ArgumentError, /level/)
    end

    it 'raises ArgumentError on empty level' do
      expect { logger.custom('', 'msg') }.to raise_error(ArgumentError, /level/)
    end

    it 'raises ArgumentError on whitespace-only level' do
      expect { logger.custom('   ', 'msg') }.to raise_error(ArgumentError, /level/)
    end

    it 'raises ArgumentError when level exceeds MAX_LEVEL_LENGTH' do
      long_level = 'x' * (Logira::Logger::MAX_LEVEL_LENGTH + 1)
      expect { logger.custom(long_level, 'msg') }.to raise_error(ArgumentError, /level/)
    end

    it 'accepts a level exactly at MAX_LEVEL_LENGTH' do
      level_at_limit = 'a' * Logira::Logger::MAX_LEVEL_LENGTH
      logger.custom(level_at_limit, 'msg')
      logger.flush
      expect(logger.sent_batches.flatten.first.level).to eq(level_at_limit)
    end
  end

  # ---------------------------------------------------------------------------
  describe 'message validation' do
    it 'raises ArgumentError on nil message' do
      expect { logger.info(nil) }.to raise_error(ArgumentError, /message/)
    end

    it 'raises ArgumentError on empty message' do
      expect { logger.info('') }.to raise_error(ArgumentError, /message/)
    end

    it 'converts non-string message to string' do
      logger.info(42)
      logger.flush
      expect(logger.sent_batches.flatten.first.message).to eq('42')
    end

    it 'truncates messages exceeding MAX_MESSAGE_BYTES and emits a warning' do
      huge   = 'x' * (Logira::Logger::MAX_MESSAGE_BYTES + 100)
      warned = false
      allow(Kernel).to receive(:warn) { |msg| warned = true if msg =~ /truncated/ }
      logger.info(huge)
      logger.flush
      expect(warned).to be true
      expect(logger.sent_batches.flatten.first.message.bytesize)
        .to be <= Logira::Logger::MAX_MESSAGE_BYTES
    end

    it 'truncation warning reports the actual stored byte count' do
      # Pure ASCII — no broken UTF-8 tail, so stored size equals MAX_MESSAGE_BYTES exactly.
      huge = 'x' * (Logira::Logger::MAX_MESSAGE_BYTES + 100)
      warned_msg = nil
      allow(Kernel).to receive(:warn) { |msg| warned_msg = msg if msg =~ /truncated/ }
      logger.info(huge)
      logger.flush
      final_size = logger.sent_batches.flatten.first.message.bytesize
      expect(warned_msg).to match(/#{final_size} bytes/)
    end

    it 'does not truncate messages exactly at MAX_MESSAGE_BYTES' do
      msg = 'a' * Logira::Logger::MAX_MESSAGE_BYTES
      logger.info(msg)
      logger.flush
      expect(logger.sent_batches.flatten.first.message.bytesize)
        .to eq(Logira::Logger::MAX_MESSAGE_BYTES)
    end

    it 'produces valid UTF-8 after truncating a multibyte message' do
      # 3-byte UTF-8 character (€); fill to just over the limit so the boundary
      # falls mid-codepoint, then verify the stored message is valid UTF-8.
      multibyte = "\u20AC" * ((Logira::Logger::MAX_MESSAGE_BYTES / 3) + 1)
      allow(Kernel).to receive(:warn)
      logger.info(multibyte)
      logger.flush
      stored = logger.sent_batches.flatten.first.message
      expect(stored.encoding).to eq(Encoding::UTF_8)
      expect(stored.valid_encoding?).to be true
    end

    it 'never stores more than MAX_MESSAGE_BYTES bytes after truncation and scrub' do
      # 4-byte UTF-8 character (𝄞); a cut after MAX_MESSAGE_BYTES bytes lands
      # inside the 4-byte sequence. scrub('') must remove (not replace) it so
      # the result stays within MAX_MESSAGE_BYTES.
      multibyte = "\u{1D11E}" * ((Logira::Logger::MAX_MESSAGE_BYTES / 4) + 1)
      allow(Kernel).to receive(:warn)
      logger.info(multibyte)
      logger.flush
      stored = logger.sent_batches.flatten.first.message
      expect(stored.bytesize).to be <= Logira::Logger::MAX_MESSAGE_BYTES
    end
  end

  # ---------------------------------------------------------------------------
  describe 'metadata validation' do
    it 'raises ArgumentError when metadata is not a Hash' do
      expect { logger.info('msg', 'not-a-hash') }.to raise_error(ArgumentError, /metadata must be a Hash/)
    end

    it 'raises ArgumentError when metadata contains non-serializable values' do
      bad = { 'value' => Float::INFINITY }
      expect { logger.info('msg', bad) }.to raise_error(ArgumentError, /non-JSON-serializable/)
    end

    it 'accepts nil metadata without error' do
      logger.info('msg', nil)
      logger.flush
      expect(logger.sent_batches.flatten.first.metadata).to be_nil
    end

    it 'accepts a valid metadata Hash' do
      meta = { 'count' => 1, 'label' => 'ok' }
      logger.info('msg', meta)
      logger.flush
      expect(logger.sent_batches.flatten.first.metadata).to eq({ 'count' => 1, 'label' => 'ok' })
    end

    it 'raises ArgumentError when metadata serializes beyond MAX_METADATA_BYTES' do
      # Build a hash whose JSON representation exceeds the limit.
      big_meta = { 'k' => 'v' * (Logira::Logger::MAX_METADATA_BYTES + 1) }
      expect { logger.info('msg', big_meta) }
        .to raise_error(ArgumentError, /exceeding the #{Logira::Logger::MAX_METADATA_BYTES}-byte limit/)
    end

    it 'accepts metadata whose JSON is exactly MAX_METADATA_BYTES bytes' do
      # Construct a hash whose JSON is exactly MAX_METADATA_BYTES bytes.
      # JSON.generate({k:""}) = '{"k":""}' = 8 bytes; each extra char in the value adds 1 byte.
      prefix = '{"k":"'
      suffix = '"}'
      value_len = Logira::Logger::MAX_METADATA_BYTES - prefix.bytesize - suffix.bytesize
      meta = { 'k' => 'a' * value_len }
      expect { logger.info('msg', meta) }.not_to raise_error
    end
  end

  # ---------------------------------------------------------------------------
  describe 'trace_id validation' do
    it 'accepts a nil trace_id' do
      logger.info('msg', nil, trace_id: nil)
      logger.flush
      expect(logger.sent_batches.flatten.first.trace_id).to be_nil
    end

    it 'accepts a trace_id within MAX_TRACE_ID_LENGTH' do
      tid = 'a' * Logira::Logger::MAX_TRACE_ID_LENGTH
      logger.info('msg', nil, trace_id: tid)
      logger.flush
      expect(logger.sent_batches.flatten.first.trace_id).to eq(tid)
    end

    it 'raises ArgumentError when trace_id exceeds MAX_TRACE_ID_LENGTH' do
      long_tid = 'x' * (Logira::Logger::MAX_TRACE_ID_LENGTH + 1)
      expect { logger.info('msg', nil, trace_id: long_tid) }
        .to raise_error(ArgumentError, /trace_id/)
    end
  end

  # ---------------------------------------------------------------------------
  describe '#flush' do
    it 'does nothing when the queue is empty' do
      logger.flush
      expect(logger.sent_batches).to be_empty
    end

    it 'sends all queued entries to send_batch' do
      3.times { |i| logger.info("msg #{i}") }
      logger.flush
      expect(logger.sent_batches.flatten.size).to eq(3)
    end

    it 'auto-flushes inline when queue reaches batch_size' do
      begin
        l = TestLogger.new(api_key: api_key, batch_size: 3, flush_interval: 60)
        3.times { |i| l.info("msg-#{i}") }
        expect(l.sent_batches).not_to be_empty
      ensure
        l&.shutdown rescue nil
      end
    end

    it 'is a no-op after shutdown' do
      logger.info('msg')
      logger.shutdown
      count_before = logger.sent_batches.flatten.size
      logger.flush
      expect(logger.sent_batches.flatten.size).to eq(count_before)
    end
  end

  # ---------------------------------------------------------------------------
  describe '#shutdown' do
    it 'drains all queued entries before returning (critical drain-loop fix)' do
      5.times { |i| logger.info("drain-test-#{i}") }
      logger.shutdown
      all_messages = logger.sent_batches.flat_map { |b| b.map(&:message) }
      expect(all_messages).to match_array(5.times.map { |i| "drain-test-#{i}" })
    end

    it 'stops drain loop after two consecutive non-progressing flushes' do
      allow(Kernel).to receive(:warn)
      # batch_size > entry count prevents auto-flush so all entries sit in the
      # queue until shutdown drains them, letting us observe the drain iterations.
      begin
        l = TestLogger.new(api_key: api_key, batch_size: 10, flush_interval: 60)
        4.times { |i| l.info("drain-fail-#{i}") }
        # Install a failing send_batch before shutdown so every drain attempt fails.
        call_count = 0
        l.define_singleton_method(:send_batch) do |batch|
          call_count += 1
          raise Errno::ECONNREFUSED, 'simulated'
        end
        l.shutdown
        # Two consecutive non-progressing iterations must break the loop.
        expect(l.sent_batches).to be_empty
        expect(call_count).to eq(2)
      ensure
        l&.shutdown rescue nil
      end
    end

    it 'is idempotent — multiple calls do not raise' do
      expect { 3.times { logger.shutdown } }.not_to raise_error
    end

    it 'warns and stops drain when entries remain unsent after drain timeout' do
      allow(Kernel).to receive(:warn)
      begin
        l = TestLogger.new(api_key: api_key, batch_size: 10, flush_interval: 60)
        3.times { |i| l.info("timeout-test-#{i}") }
        # DRAIN_TIMEOUT = 0 causes the deadline check to fire immediately on the
        # first loop iteration, before any flush attempt, leaving entries unsent.
        stub_const('Logira::Logger::DRAIN_TIMEOUT', 0)
        warned_drain = false
        allow(Kernel).to receive(:warn) { |msg| warned_drain = true if msg =~ /unsent/ }
        l.shutdown
        expect(warned_drain).to be true
      ensure
        l&.shutdown rescue nil
      end
    end

    it 'silently discards entries enqueued after shutdown' do
      logger.shutdown
      expect { logger.info('too late') }.not_to raise_error
      expect(logger.sent_batches).to be_empty
    end

    it 'deregisters the logger from the Logira registry' do
      logger.shutdown
      registry = Logira.instance_variable_get(:@registry)
      expect(registry).not_to include(logger)
    end
  end

  # ---------------------------------------------------------------------------
  describe 'retry and drop behavior' do
    it 'requeues entries and increments the retry counter on a transport failure' do
      allow(Kernel).to receive(:warn)
      logger.info('retry-me')
      logger.simulate_error(Errno::ECONNREFUSED.new)
      logger.flush
      queue = logger.instance_variable_get(:@queue)
      expect(queue.size).to eq(1)
      expect(queue.first.retries).to eq(1)
      expect(queue.first.message).to eq('retry-me')
    end

    it 'permanently drops an entry after MAX_ENTRY_RETRIES consecutive failures' do
      allow(Kernel).to receive(:warn)
      logger.info('drop-me')
      Logira::Logger::MAX_ENTRY_RETRIES.times do
        logger.simulate_error(Errno::ECONNREFUSED.new)
        logger.flush
      end
      expect(logger.instance_variable_get(:@queue)).to be_empty
      expect(logger.sent_batches).to be_empty
    end

    it 'consumes entries on success and leaves the queue empty' do
      logger.info('send-me')
      logger.flush
      expect(logger.instance_variable_get(:@queue)).to be_empty
      expect(logger.sent_batches.flatten.first.message).to eq('send-me')
    end

    it 're-queues entries on HTTP 429 (rate limit) rather than dropping permanently' do
      allow(Kernel).to receive(:warn)
      logger.info('rate-limited')
      # 429 is NOT a permanent client error — send_batch raises RuntimeError for it
      # (falls through the 4xx drop guard), and flush_once re-queues the batch.
      logger.define_singleton_method(:send_batch) do |batch|
        raise RuntimeError, 'HTTP 429: Too Many Requests'
      end
      logger.flush
      queue = logger.instance_variable_get(:@queue)
      expect(queue.size).to eq(1)
      expect(queue.first.retries).to eq(1)
      expect(queue.first.message).to eq('rate-limited')
    end
  end

  # ---------------------------------------------------------------------------
  describe 'queue overflow' do
    it 'drops the oldest entry and warns when queue is at MAX_QUEUE_SIZE' do
      mutex = logger.instance_variable_get(:@mutex)
      queue = logger.instance_variable_get(:@queue)
      mutex.synchronize do
        Logira::Logger::MAX_QUEUE_SIZE.times do |i|
          queue << Logira::LogEntry.new(level: 'info', message: "old-#{i}")
        end
      end
      warned = false
      allow(Kernel).to receive(:warn) { |msg| warned = true if msg =~ /capacity/ }
      logger.info('new-entry')
      expect(warned).to be true
      expect(queue.map(&:message)).not_to include('old-0')
      expect(queue.last.message).to eq('new-entry')
    end
  end
end

# ---------------------------------------------------------------------------
RSpec.describe Logira::LogEntry do
  describe '#to_h' do
    it 'always includes level and message' do
      h = Logira::LogEntry.new(level: 'info', message: 'hello').to_h
      expect(h[:level]).to eq('info')
      expect(h[:message]).to eq('hello')
    end

    it 'omits nil and empty optional fields' do
      h = Logira::LogEntry.new(level: 'info', message: 'hi').to_h
      expect(h.keys).to match_array(%i[level message])
    end

    it 'includes all optional fields when present' do
      entry = Logira::LogEntry.new(
        level:       'warn',
        message:     'world',
        metadata:    { key: 'val' },
        environment: 'production',
        service:     'api',
        hostname:    'host1',
        trace_id:    'abc-123'
      )
      h = entry.to_h
      expect(h[:metadata]).to eq({ key: 'val' })
      expect(h[:environment]).to eq('production')
      expect(h[:service]).to eq('api')
      expect(h[:hostname]).to eq('host1')
      expect(h[:trace_id]).to eq('abc-123')
    end

    it 'shallow-dups metadata so top-level caller mutations are isolated' do
      original = { key: 'original' }
      entry    = Logira::LogEntry.new(level: 'info', message: 'hi', metadata: original)
      original[:key] = 'mutated'
      expect(entry.metadata[:key]).to eq('original')
    end
  end
end

# ---------------------------------------------------------------------------
RSpec.describe Logira::LogLevel do
  describe '.valid?' do
    it 'returns true for all standard levels' do
      %w[info warn error debug].each do |lvl|
        expect(Logira::LogLevel.valid?(lvl)).to be true
      end
    end

    it 'is case-insensitive' do
      expect(Logira::LogLevel.valid?('INFO')).to be true
    end

    it 'returns false for unknown levels' do
      expect(Logira::LogLevel.valid?('critical')).to be false
      expect(Logira::LogLevel.valid?('')).to be false
    end
  end
end
