# frozen_string_literal: true

require_relative 'logira/log_level'
require_relative 'logira/log_entry'
require_relative 'logira/logger'

module Logira
  @registry       = []
  @registry_mutex = Mutex.new

  def self.register(logger)
    @registry_mutex.synchronize { @registry << logger }
  end

  def self.deregister(logger)
    @registry_mutex.synchronize { @registry.delete(logger) }
  end

  # Single at_exit registered once at load time — not per-instance.
  at_exit do
    loggers = @registry_mutex.synchronize { @registry.dup }
    loggers.each do |logger|
      begin
        logger.shutdown
      rescue StandardError => e
        Kernel.warn "[logira-sdk] error during shutdown: #{e.message}"
      end
    end
  end
end
