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

# The adapter's specs go to Puma servers of their own: plain HTTP, HTTPS, and HTTPS that wants a
# client certificate. Overridable so that several checkouts can run their suites side by side
HTTP_PORT = Integer(ENV.fetch('FARADAY_PATRON_HTTP_PORT', 9101))
HTTPS_PORT = Integer(ENV.fetch('FARADAY_PATRON_HTTPS_PORT', 9143))
MTLS_PORT = Integer(ENV.fetch('FARADAY_PATRON_MTLS_PORT', 9144))

servers = [
  Fork.new { PatronTestServer.start(false, HTTP_PORT) },
  Fork.new { PatronTestServer.start(true, HTTPS_PORT) },
  Fork.new { PatronTestServer.start(true, MTLS_PORT, client_ca: File.join(__dir__, 'support', 'certs', 'client_ca.pem')) }
]

def wait_for_port(port, timeout: 15)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
  loop do
    TCPSocket.new('127.0.0.1', port).close
    return
  rescue Errno::ECONNREFUSED, Errno::ECONNRESET
    raise "Test server on port #{port} did not come up in #{timeout}s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

    sleep 0.05
  end
end

[HTTP_PORT, HTTPS_PORT, MTLS_PORT].each { |port| wait_for_port(port) }

# Patron 1.1 does not have Session#cert_store, nor the other SSL options that came with it, and its
# read_timeout covers connecting and uploading. Specs tagged :next_patron need what came after it
NEXT_PATRON = Patron::Session.method_defined?(:cert_store=)

RSpec.configure do |config|
  config.example_status_persistence_file_path = '.rspec_status'
  config.expect_with(:rspec) { |c| c.syntax = :expect }
  config.order = :random
  RSpec::Expectations.configuration.warn_about_potential_false_positives = false

  config.before(:each, :next_patron) do
    skip "needs a Patron newer than #{Patron::VERSION} (PATRON_GIT=master bundle install)" unless NEXT_PATRON
  end

  config.after(:suite) do
    servers.each { |s| s.kill('TERM') }
    servers.each(&:wait)
  end
end
