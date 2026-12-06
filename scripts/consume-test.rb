#!/usr/bin/env ruby
# frozen_string_literal: true
#
# Sends 80 test logs across 4 services to verify end-to-end SDK behaviour.
# Usage:
#   export LOGIRA_API_KEY=lgr_sandbox_<your-key>
#   ruby scripts/consume-test.rb

$LOAD_PATH.unshift(File.join(__dir__, '..', 'lib'))
require 'logira'

api_key = ENV['LOGIRA_API_KEY']
if api_key.nil? || api_key.strip.empty?
  abort 'Set LOGIRA_API_KEY to your sandbox project API key before running this script.'
end

SERVICES = %w[web-api auth-service worker mailer].freeze
LEVELS   = %w[info warn error debug].freeze

loggers = SERVICES.map do |svc|
  Logira::Logger.new(
    api_key:        api_key,
    service:        svc,
    environment:    'sandbox',
    batch_size:     20,
    flush_interval: 2
  )
end

puts "Sending 80 logs across #{SERVICES.size} services (#{SERVICES.join(', ')})..."

80.times do |i|
  service = SERVICES[i % SERVICES.size]
  level   = LEVELS[i % LEVELS.size]
  logger  = loggers[i % SERVICES.size]

  logger.custom(
    level,
    "consume-test log #{i + 1}: #{level} event from #{service}",
    { 'index' => i + 1, 'batch_group' => ((i / 20) + 1), 'run_id' => Process.pid.to_s }
  )
  sleep 0.05
end

puts 'Flushing all loggers...'
loggers.each(&:shutdown)
puts "Done — 80 logs sent across #{SERVICES.size} services."
