# frozen_string_literal: true

if ENV['COVERAGE']
  require 'simplecov'
  SimpleCov.start { add_filter '/spec/' }
end

require 'rspec'
require 'socket'
require 'faraday/patron'

warn "Faraday #{Faraday::VERSION}, Patron #{Patron::VERSION}, #{Patron.libcurl_version}"

Dir[File.join(__dir__, 'support', '*.rb')].each { |fn| require fn }

# The specs go to Puma servers of their own, on free ports: plain HTTP, HTTPS, and HTTPS that wants
# a client certificate
HTTP_PORT, HTTPS_PORT, MTLS_PORT = Array.new(3) { TCPServer.open('127.0.0.1', 0) { |s| s.addr[1] } }
server_pids = [
  fork { TestServer.start(HTTP_PORT) },
  fork { TestServer.start(HTTPS_PORT, ssl: true) },
  fork { TestServer.start(MTLS_PORT, ssl: true, client_ca: File.join(__dir__, 'support', 'certs', 'client_ca.pem')) }
]
at_exit do
  Process.kill('KILL', *server_pids)
  server_pids.each { |pid| Process.wait(pid) }
end

deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
[HTTP_PORT, HTTPS_PORT, MTLS_PORT].each do |port|
  TCPSocket.new('127.0.0.1', port).close
rescue Errno::ECONNREFUSED
  raise "The test server on port #{port} did not come up" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

  sleep 0.05
  retry
end

# Patron 1.1 does not have Session#cert_store, nor the other SSL options that came with it, and its
# read_timeout covers connecting and uploading. Specs tagged :next_patron need what came after it
NEXT_PATRON = Patron::Session.method_defined?(:cert_store=)

RSpec.configure do |config|
  config.example_status_persistence_file_path = '.rspec_status'
  config.expect_with(:rspec) { |c| c.syntax = :expect }
  config.order = :random

  config.before(:each, :next_patron) do
    skip "needs a Patron newer than #{Patron::VERSION} (PATRON_GIT=master bundle install)" unless NEXT_PATRON
  end
end
