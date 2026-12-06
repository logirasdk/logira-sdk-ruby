# frozen_string_literal: true

module Logira
  # Nil contract: level and message are always non-empty Strings (guaranteed by Logger#enqueue).
  # environment, service, hostname, and trace_id may be nil; to_h omits nil/empty optional fields.
  # metadata may be nil or a Hash (shallow-duped at construction time).
  class LogEntry
    attr_reader :level, :message, :metadata, :environment, :service, :hostname, :trace_id
    attr_reader :retries  # internal retry counter; not serialized to the API

    def initialize(level:, message:, metadata: nil, environment: nil, service: nil, hostname: nil, trace_id: nil)
      @level       = level
      @message     = message.to_s
      # Shallow dup snapshots the caller's hash at enqueue time. Nested mutable
      # objects (Arrays, inner Hashes) are still shared by reference; callers
      # should not mutate nested values after logging.
      @metadata    = metadata.nil? ? nil : metadata.dup
      @environment = environment&.to_s
      @service     = service&.to_s
      @hostname    = hostname&.to_s
      @trace_id    = trace_id&.to_s
      @retries     = 0
    end

    def increment_retries!
      @retries += 1
    end

    def to_h
      h = { level: level, message: message }
      h[:metadata]    = metadata    unless metadata.nil?
      h[:environment] = environment unless environment.nil? || environment.empty?
      h[:service]     = service     unless service.nil?    || service.empty?
      h[:hostname]    = hostname    unless hostname.nil?   || hostname.empty?
      h[:trace_id]    = trace_id    unless trace_id.nil?   || trace_id.empty?
      h
    end
  end
end
