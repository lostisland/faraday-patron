# frozen_string_literal: true

# Faraday's own integration specs (httpbin, two proxies and an HTTPS server of their own) with Patron
# as the default adapter. `rake faraday:integration` checks them out; compose.yml runs them locally.

require 'fileutils'
require 'json'
require 'socket'
require 'tmpdir'
require 'uri'

$LOAD_PATH.unshift(File.expand_path('../../lib', __dir__))
require 'faraday/patron'

Faraday.default_adapter = :patron

# Faraday's integration helper switches WebMock off and on around every example. It is not loaded
# at all here, since it hooks into Patron::Session
module WebMock
  def self.disable! = nil
  def self.enable! = nil
  def self.disable_net_connect!(**) = nil
end

faraday_support = File.join(Gem.loaded_specs.fetch('faraday').full_gem_path, 'spec', 'support')
require File.join(faraday_support, 'helper_methods')
require File.join(faraday_support, 'integration_helper')
Dir[File.join(faraday_support, 'integration', '*.rb')].each { |path| require path }

# What the adapter can not do, by full example description, with the reason
UNSUPPORTED = {
  # It expects on_data to get exactly the ten chunks httpbin sent, where libcurl may hand over several at once
  'Faraday::RequestOptions streaming with on_data streams response body in chunks' =>
    'on_data is called with what has arrived, which may be several of the chunks the server sent'
}.freeze

# What needs the SSL options that came after Patron 1.1 (see Faraday::Adapter::Patron::PATRON_FEATURES)
NEXT_PATRON = Patron::Session.method_defined?(:cert_store=)
NEEDS_NEXT_PATRON = [
  'Faraday::SSLOptions custom CA accepts the certificate when the CA is given as cert_store',
  'Faraday::SSLOptions hostname verification accepts a mismatching hostname when verify_hostname is false',
  'Faraday::SSLOptions hostname verification still verifies the CA when verify_hostname is false',
  'Faraday::SSLOptions client certificates accepts clients presenting a certificate signed by the expected CA',
  'Faraday::SSLOptions client certificates rejects clients presenting a certificate signed by another CA'
].freeze

RSpec.configure do |config|
  config.include Faraday::HelperMethods
  config.disable_monkey_patching!
  config.order = :defined

  config.before do |example|
    reason = UNSUPPORTED[example.full_description]
    skip(reason) if reason
    if !NEXT_PATRON && NEEDS_NEXT_PATRON.include?(example.full_description)
      skip("needs a Patron newer than #{Patron::VERSION}")
    end
  end

  config.before(:suite) do
    warn "Faraday #{Faraday::VERSION} integration specs with #{Faraday.default_adapter}, " \
         "Patron #{Patron::VERSION}, #{Patron.libcurl_version}"
  end
end
