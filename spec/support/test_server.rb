# frozen_string_literal: true

require 'rack'
require 'rack/builder'
require 'puma'
require 'puma/server'
require 'puma/minissl'

# Puma serving config.ru, over plain HTTP, over HTTPS, or over HTTPS that wants a client certificate
# signed by `client_ca`
module TestServer
  CONFIG_RU = File.join(__dir__, 'config.ru')
  CERT_DIR = File.join(__dir__, 'certs')

  def self.start(port, ssl: false, client_ca: nil)
    Signal.trap('INT', 'EXIT')
    server = Puma::Server.new(Rack::Builder.new_from_string(File.read(CONFIG_RU), CONFIG_RU), nil, max_threads: 5)
    if ssl
      server.add_ssl_listener('127.0.0.1', port, ssl_context(client_ca))
    else
      server.add_tcp_listener('127.0.0.1', port)
    end
    server.run.join
  end

  def self.ssl_context(client_ca)
    ctx = Puma::MiniSSL::Context.new
    ctx.key = File.join(CERT_DIR, 'privkey.pem')
    ctx.cert = File.join(CERT_DIR, 'cacert.pem')
    if client_ca
      ctx.ca = client_ca
      ctx.verify_mode = Puma::MiniSSL::VERIFY_PEER | Puma::MiniSSL::VERIFY_FAIL_IF_NO_PEER_CERT
    else
      ctx.verify_mode = Puma::MiniSSL::VERIFY_NONE
    end
    ctx
  end
end
