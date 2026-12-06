# frozen_string_literal: true

module Logira
  module LogLevel
    INFO  = 'info'
    WARN  = 'warn'
    ERROR = 'error'
    DEBUG = 'debug'

    ALL = [INFO, WARN, ERROR, DEBUG].freeze

    def self.valid?(level)
      ALL.include?(level.to_s.downcase)
    end
  end
end
