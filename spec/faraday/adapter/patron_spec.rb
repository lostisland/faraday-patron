# frozen_string_literal: true

require 'openssl'
require 'socket'
require 'stringio'
require 'async'

# The adapter against the suite's own Puma servers. Faraday's own integration specs, which need
# httpbin and two proxies, are run by `rake faraday:integration` (see spec/faraday_integration/)
RSpec.describe Faraday::Adapter::Patron do
  let(:http_url) { "http://localhost:#{HTTP_PORT}" }
  let(:https_url) { "https://localhost:#{HTTPS_PORT}" }
  let(:mtls_url) { "https://localhost:#{MTLS_PORT}" }
  let(:certs) { File.expand_path('../../support/certs', __dir__) }
  let(:ca_file) { File.join(certs, 'cacert.pem') }
  let(:ca) { OpenSSL::X509::Certificate.new(File.read(ca_file)) }
  let(:conn) { connection }

  def connection(url = http_url, options = {}, &config)
    Faraday.new(url, options) { |f| f.adapter :patron, &config }
  end

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # A one-shot HTTP server writing `response` verbatim, for what Puma will not send
  def with_raw_response(response)
    server = TCPServer.new('127.0.0.1', 0)
    thread = Thread.new do
      conn = server.accept
      nil while (line = conn.gets) && line != "\r\n"
      conn.write(response)
      conn.close
    end
    yield "http://127.0.0.1:#{server.addr[1]}"
  ensure
    thread&.join(5)
    server&.close
  end

  # A directory with the test CA in it, hashed as `openssl rehash` leaves it
  def with_ca_directory
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, format('%08x.0', ca.subject.hash)), ca.to_pem)
      yield dir
    end
  end

  it 'is registered as :patron' do
    expect(Faraday::Adapter.lookup_middleware(:patron)).to eq(described_class)
  end

  describe 'requests' do
    it 'sends the method, path, query and headers' do
      echoed = readback(conn.get('/test', { q: 'a b' }, 'X-Custom' => 'yes').body)

      expect(echoed.request_method).to eq('GET')
      expect(echoed.fullpath).to eq('/test?q=a+b')
      expect(echoed.header['x-custom']).to eq(['yes'])
      expect(echoed.header['user-agent']).to eq(["Faraday v#{Faraday::VERSION}"])
    end

    it 'sends a body with any method, and an empty one when there is none' do
      %i[post put patch get delete].each do |verb|
        echoed = readback(conn.run_request(verb, '/test', 'the body', 'Content-Type' => 'text/plain').body)
        expect([echoed.request_method, echoed.body]).to eq([verb.to_s.upcase, 'the body'])
      end
      expect(readback(conn.post('/test').body).body).to eq('')
    end

    it "sends a body without a Content-Type when there is none, rather than libcurl's form type" do
      expect(readback(conn.post('/test', 'raw').body).header).not_to have_key('content-type')
    end

    it 'keeps a Content-Type the configuration block sets for bodies without one' do
      conn = connection { |session| session.headers['Content-Type'] = 'application/json' }

      expect(readback(conn.post('/test', '{}').body).header['content-type']).to eq(['application/json'])
    end

    it 'sends one User-Agent whatever its casing, and none when the request removes it' do
      conn = connection(http_url, headers: { 'user-agent' => 'MyApp' })
      expect(readback(conn.get('/test').body).header['user-agent']).to eq(['MyApp'])

      response = connection.get('/test') { |req| req.headers.delete('User-Agent') }
      expect(readback(response.body).header).not_to have_key('user-agent')
    end

    it 'lets a request header replace a configuration block header that differs in case' do
      conn = connection(http_url, headers: { 'x-thing' => 'faraday' }) { |session| session.headers['X-Thing'] = 'block' }

      expect(readback(conn.get('/test').body).header['x-thing']).to eq(['faraday'])
    end

    it 'refuses a header with a CR or LF in it rather than send the header it would start' do
      expect { conn.get('/test', nil, 'X-A' => "a\r\nX-Injected: 1") }.to raise_error(ArgumentError, /CR, LF or NUL/)
      expect { conn.get('/test', nil, "X-A\nX-Injected: 1" => 'a') }.to raise_error(ArgumentError, /CR, LF or NUL/)
    end

    it 'sends OPTIONS with or without a body, and TRACE without one' do
      expect(readback(conn.options('/test').body).request_method).to eq('OPTIONS')
      echoed = readback(conn.run_request(:options, '/test', 'the body', 'Content-Type' => 'text/plain').body)
      expect([echoed.request_method, echoed.body]).to eq(['OPTIONS', 'the body'])

      expect(readback(conn.trace('/test').body).request_method).to eq('TRACE')
      expect { conn.run_request(:trace, '/test', 'the body', nil) }.to raise_error(ArgumentError, /TRACE/)
    end

    it 'sends a HEAD request and gives an empty body' do
      response = conn.head('/test')

      expect(response.status).to eq(200)
      expect(response.body).to eq('')
      expect(response.headers['Content-Type']).to eq('application/json')
    end

    it 'streams a body that responds to #read' do
      echoed = readback(conn.put('/test', StringIO.new('x' * 200_000), 'Content-Type' => 'application/octet-stream').body)

      expect(echoed.body).to eq('x' * 200_000)
    end
  end

  describe 'responses' do
    it 'gives the status, the reason phrase and the headers' do
      response = conn.get('/')

      expect(response.status).to eq(200)
      expect(response.reason_phrase).to eq('OK')
      expect(response.headers).to be_a(Faraday::Utils::Headers)
      expect(response.headers['content-length']).to eq('7')
      expect(conn.head('/').headers['CONTENT-LENGTH']).to eq('7')
    end

    it 'joins a header received more than once' do
      expect(conn.get('/repetitiveheader').headers['Set-Cookie']).to eq('a=1, b=2')
    end

    it 'leaves the headers of a 304 alone, since there is no body that was decompressed' do
      with_raw_response("HTTP/1.1 304 Not Modified\r\nContent-Encoding: gzip\r\nContent-Length: 1234\r\n\r\n") do |url|
        headers = connection(url).get('/').headers

        expect(headers['Content-Encoding']).to eq('gzip')
        expect(headers['Content-Length']).to eq('1234')
      end
    end

    it 'tags the body with the charset of its Content-Type, and leaves it binary for one Ruby does not know' do
      with_raw_response("HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 2\r\n\r\n\xC3\xA9".b) do |url|
        expect(connection(url).get('/').body).to eq('é')
      end
      with_raw_response("HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=klingon\r\nContent-Length: 2\r\n\r\nhi") do |url|
        expect(connection(url).get('/').body.encoding).to eq(Encoding::BINARY)
      end
    end

    it 'does not follow redirects, unless the configuration block says so' do
      response = conn.get('/redirect')
      expect(response.status).to eq(301)
      expect(response.headers['Location']).to eq("http://localhost:#{HTTP_PORT}/test")

      conn = connection { |session| session.max_redirects = 2 }
      expect(readback(conn.get('/redirect').body).fullpath).to eq('/test')
    end

    it 'asks for compression, decompresses the body, and drops Content-Encoding and the compressed Content-Length' do
      expect(readback(conn.get('/test').body).header['accept-encoding'].first).to include('gzip')

      response = conn.get('/deflate-compressed')

      expect(response.body).to start_with('Some highly compressible data')
      expect(response.headers['Content-Encoding']).to be_nil
      expect(response.headers['Content-Length']).to eq(response.body.bytesize.to_s)
    end

    it 'does not ask for compression with a Range header' do
      expect(readback(conn.get('/test', nil, 'Range' => 'bytes=0-1').body).header).not_to have_key('accept-encoding')
    end

    it 'leaves the body compressed when compression is turned off in the configuration block' do
      conn = connection { |session| session.automatic_content_encoding = false }

      response = conn.get('/deflate-compressed', nil, 'Accept-Encoding' => 'deflate')

      expect(response.headers['Content-Encoding']).to eq('deflate')
      expect(Zlib::Inflate.inflate(response.body)).to start_with('Some highly compressible data')
    end

    it 'drops Content-Encoding when an Accept-Encoding from the configuration block has libcurl decompress' do
      conn = connection do |session|
        session.automatic_content_encoding = false
        session.headers['Accept-Encoding'] = 'gzip, deflate'
      end

      response = conn.get('/deflate-compressed')

      expect(response.body).to start_with('Some highly compressible data')
      expect(response.headers['Content-Encoding']).to be_nil
    end
  end

  describe 'streaming with on_data' do
    it 'hands over the body in chunks, with the running total and the env' do
      chunks = []
      seen = []

      response = conn.get('/counter?lines=20000') do |req|
        req.options.on_data = proc do |chunk, total, env|
          chunks << chunk
          seen << [total, env.status, env.response_headers['Content-Type']]
        end
      end

      expect(response.status).to eq(200)
      expect(response.body).to eq('')
      expect(chunks.join).to eq((0...20_000).map { |i| format("%07d\n", i) }.join)
      expect(seen.map(&:first)).to eq(chunks.each_with_object([]) { |chunk, totals| totals << (totals.last.to_i + chunk.bytesize) })
      expect(seen.map { |s| s.drop(1) }.uniq).to eq([[200, 'text/plain']])
      expect(response.headers['Content-Length']).to eq('160000')
    end

    it 'calls on_data once with an empty chunk when the body is empty' do
      streamed = []

      conn.get('/no-content') { |req| req.options.on_data = proc { |chunk, total| streamed << [chunk, total] } }

      expect(streamed).to eq([['', 0]])
    end

    it 'streams a decompressed body' do
      chunks = []

      response = conn.get('/deflate-compressed') { |req| req.options.on_data = proc { |chunk, _| chunks << chunk } }

      expect(chunks.join).to start_with('Some highly compressible data')
      expect(response.headers['Content-Encoding']).to be_nil
      expect(response.headers['Content-Length']).to eq(chunks.join.bytesize.to_s)
    end

    it 'lets an exception from on_data through, and the connection stays usable' do
      expect do
        conn.get('/counter?lines=200000') { |req| req.options.on_data = proc { raise ArgumentError, 'enough' } }
      end.to raise_error(ArgumentError, 'enough')

      expect(conn.get('/test').status).to eq(200)
    end
  end

  describe 'timeouts' do
    it 'raises TimeoutError when the response does not start within the timeout' do
      conn = connection(http_url, request: { timeout: 0.3 })

      expect { conn.get('/timeout?millis=2000') }.to raise_error(Faraday::TimeoutError)
    end

    it 'raises TimeoutError when connecting takes longer than open_timeout' do
      # Accepts the connection and never answers the TLS handshake, which open_timeout covers
      server = TCPServer.new('127.0.0.1', 0)
      conn = connection("https://127.0.0.1:#{server.addr[1]}", request: { open_timeout: 0.3, timeout: 10 })

      started = monotonic
      expect { conn.get('/') }.to raise_error(Faraday::TimeoutError)
      expect(monotonic - started).to be < 3
    ensure
      server&.close
    end

    it 'lets a request override the connection timeout' do
      conn = connection(http_url, request: { timeout: 0.2 })

      expect(conn.get('/timeout?millis=500') { |req| req.options.timeout = 5 }.status).to eq(200)
    end

    it 'bounds the wait for each piece of the body, not the whole transfer' do
      response = connection(http_url, request: { read_timeout: 1 }).get('/slow-chunks?count=6&delay=0.3')

      expect(response.body.bytesize).to eq(6 * 1024)
    end

    it 'does not count connecting against the read timeout' do
      # Accepts the connection and never answers the TLS handshake
      server = TCPServer.new('127.0.0.1', 0)
      conn = connection("https://127.0.0.1:#{server.addr[1]}", request: { open_timeout: 1.5, read_timeout: 0.2 })

      started = monotonic
      expect { conn.get('/') }.to raise_error(Faraday::TimeoutError) { |e| expect(e.message).not_to match(/read timeout/i) }
      expect(monotonic - started).to be > 1.2
    ensure
      server&.close
    end

    it 'does not count a slow upload against the read timeout' do
      slow_body = Class.new do
        def initialize = @chunks = Array.new(6) { 'x' * 1024 }
        def size = 6 * 1024

        def read(_length = nil, buffer = nil)
          chunk = @chunks.shift or return nil
          sleep 0.2
          buffer ? buffer.replace(chunk) : chunk
        end
      end.new
      conn = connection(http_url, request: { read_timeout: 0.5 })

      echoed = readback(conn.put('/test', slow_body, 'Content-Type' => 'application/octet-stream').body)

      expect(echoed.body.bytesize).to eq(6 * 1024)
    end
  end

  describe 'errors' do
    it 'raises ConnectionFailed when the connection is refused or the host does not resolve' do
      expect { connection('http://127.0.0.1:1').get('/') }.to raise_error(Faraday::ConnectionFailed) { |e|
        expect(e.wrapped_exception).to be_a(Patron::ConnectionFailed)
      }
      expect { connection('http://patron-test.invalid').get('/') }.to raise_error(Faraday::ConnectionFailed)
    end

    it 'raises Faraday::Error when the configuration block aborts a download' do
      conn = connection { |session| session.download_byte_limit = 1024 }

      expect { conn.get('/counter?lines=200000') }.to raise_error(Faraday::Error) { |e|
        expect(e).not_to be_a(Faraday::ConnectionFailed)
        expect(e.wrapped_exception).to be_a(Patron::DownloadLimitExceeded)
      }
    end
  end

  describe 'ssl' do
    it 'rejects a certificate it can not verify' do
      expect { connection(https_url).get('/test') }.to raise_error(Faraday::SSLError)
    end

    it 'verifies the certificate against ca_file' do
      expect(connection(https_url, ssl: { ca_file: ca_file }).get('/test').status).to eq(200)
    end

    it 'verifies the certificate against ca_path' do
      with_ca_directory do |dir|
        expect(connection(https_url, ssl: { ca_path: dir }).get('/test').status).to eq(200)
      end
    end

    it 'does not verify with verify: false or VERIFY_NONE' do
      expect(connection(https_url, ssl: { verify: false }).get('/test').status).to eq(200)
      expect(connection(https_url, ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE }).get('/test').status).to eq(200)
    end

    it 'lets verify_mode win over verify, as Net::HTTP does' do
      conn = connection(https_url, ssl: { verify: false, verify_mode: OpenSSL::SSL::VERIFY_PEER })

      expect { conn.get('/test') }.to raise_error(Faraday::SSLError)
    end

    it 'lets verify: true override an insecure configuration block' do
      conn = connection(https_url, ssl: { verify: true }) { |session| session.insecure = true }

      expect { conn.get('/test') }.to raise_error(Faraday::SSLError)
    end

    it 'checks the host name unless verify_hostname is false' do
      url = "https://127.0.0.1:#{HTTPS_PORT}"

      expect { connection(url, ssl: { ca_file: ca_file }).get('/test') }.to raise_error(Faraday::SSLError, /127\.0\.0\.1/)
      expect(connection(url, ssl: { ca_file: ca_file, verify_hostname: false }).get('/test').status).to eq(200)
    end

    it 'lets verify_hostname: true or verify: true override a configuration block that turned the check off' do
      url = "https://127.0.0.1:#{HTTPS_PORT}"
      [{ verify_hostname: true }, { verify: true }].each do |ssl|
        conn = connection(url, ssl: { ca_file: ca_file, **ssl }) { |session| session.verify_hostname = false }

        expect { conn.get('/test') }.to raise_error(Faraday::SSLError, /127\.0\.0\.1/)
      end
    end

    it 'requires a TLS version with min_version' do
      [:TLS1_2, 'TLSv1_2', OpenSSL::SSL::TLS1_2_VERSION].each do |version|
        expect(connection(https_url, ssl: { ca_file: ca_file, min_version: version }).get('/test').status).to eq(200)
      end
      expect { connection(https_url, ssl: { min_version: :SSL3 }).get('/test') }.to raise_error(ArgumentError, /SSL3/)
    end

    it "takes Net::HTTP's SSLv23 and TLS as any version" do
      %w[SSLv23 TLS].each do |version|
        expect(connection(https_url, ssl: { ca_file: ca_file, version: version }).get('/test').status).to eq(200)
      end
    end

    it 'allows only the cipher suites given with ciphers' do
      ['ECDHE+AESGCM', %w[ECDHE+AESGCM ECDHE+CHACHA20]].each do |ciphers|
        expect(connection(https_url, ssl: { ca_file: ca_file, ciphers: ciphers }).get('/test').status).to eq(200)
      end
      expect { connection(https_url, ssl: { ca_file: ca_file, ciphers: 'NOT-A-CIPHER' }).get('/test') }
        .to raise_error(Faraday::SSLError)
    end

    describe 'client certificates' do
      let(:cert) { OpenSSL::X509::Certificate.new(File.read(File.join(certs, 'client_cert.pem'))) }
      let(:key) { OpenSSL::PKey.read(File.read(File.join(certs, 'client_key.pem')), 'patron') }

      # Puma refuses with a TLS alert or by resetting the connection, whichever wins the race; a reset is
      # not an SSL error, the same as with Net::HTTP. Faraday's integration specs check the alert
      it 'is refused by the server without one' do
        expect { connection(mtls_url, ssl: { ca_file: ca_file }).get('/peercert') }.to raise_error(Faraday::Error)
      end

      it 'presents a certificate and key given as OpenSSL objects or as PEM text' do
        [{ client_cert: cert, client_key: key }, { client_cert: cert.to_pem, client_key: key.private_to_pem }].each do |ssl|
          expect(connection(mtls_url, ssl: { ca_file: ca_file, **ssl }).get('/peercert').body).to include('CN=patron-test-client')
        end
      end

      it 'presents a certificate followed by its chain' do
        chain = OpenSSL::X509::Certificate.new(File.read(File.join(certs, 'client_ca.pem')))
        conn = connection(mtls_url, ssl: { ca_file: ca_file, client_cert: [cert, chain], client_key: key })

        expect(conn.get('/peercert').body).to include('CN=patron-test-client')
      end

      it 'presents a certificate and key given as paths' do
        conn = connection(mtls_url, ssl: { ca_file: ca_file, client_cert: File.join(certs, 'client_cert.pem'),
                                           client_key: File.join(certs, 'client_key.pem') }) do |session|
          session.ssl_key_password = 'patron'
        end

        expect(conn.get('/peercert').body).to include('CN=patron-test-client')
      end

      it 'presents one along with a store as cert_store' do
        store = OpenSSL::X509::Store.new.tap { |s| s.add_cert(ca) }
        conn = connection(mtls_url, ssl: { cert_store: store, client_cert: cert, client_key: key })

        expect(conn.get('/peercert').body).to include('CN=patron-test-client')
      end
    end

    describe 'cert_store' do
      let(:store) { OpenSSL::X509::Store.new.tap { |s| s.add_cert(ca) } }

      it 'verifies the certificate against an OpenSSL::X509::Store' do
        expect(connection(https_url, ssl: { cert_store: store }).get('/test').status).to eq(200)
      end

      it 'does not trust what libcurl trusts by default instead' do
        default_store = OpenSSL::X509::Store.new.tap(&:set_default_paths)

        expect { connection(https_url, ssl: { cert_store: default_store }).get('/test') }
          .to raise_error(Faraday::SSLError) { |e| expect(e.wrapped_exception).to be_a(Patron::CertificateVerificationError) }
      end

      it 'checks the host name with a store unless verify_hostname is false' do
        url = "https://127.0.0.1:#{HTTPS_PORT}"

        expect { connection(url, ssl: { cert_store: store }).get('/test') }.to raise_error(Faraday::SSLError, /127\.0\.0\.1/)
        expect(connection(url, ssl: { cert_store: store, verify_hostname: false }).get('/test').status).to eq(200)
      end

      # Patron verifies each connection with a store, and so never reuses one, where libcurl keeps
      # the connection it verified against a CA file
      it 'verifies every connection with a store, where libcurl reuses one verified against ca_file' do
        client_ports = lambda do |ssl|
          conn = connection(https_url, ssl: ssl)
          Array.new(2) { readback(conn.get('/test').body).client_port }.uniq.size
        end

        expect(client_ports.call(cert_store: store)).to eq(2)
        expect(client_ports.call(ca_file: ca_file)).to eq(1)
      end

      it 'lets a store from Faraday replace a CA file from the configuration block' do
        conn = connection(https_url, ssl: { cert_store: OpenSSL::X509::Store.new }) { |session| session.cert_bundle_path = ca_file }

        expect { conn.get('/test') }.to raise_error(Faraday::SSLError, /cert_store/)
      end

      it 'uses ca_file instead when it is given as well' do
        conn = connection(https_url, ssl: { cert_store: OpenSSL::X509::Store.new, ca_file: ca_file })

        expect(conn.get('/test').status).to eq(200)
      end
    end
  end

  describe 'proxies' do
    it 'tunnels HTTPS through the proxy Faraday gives, with its credentials escaped' do
      with_connect_proxy do |proxy, heads|
        conn = connection(https_url, proxy: { uri: "http://#{proxy}", user: 'us:er', password: 'p@ss word' }, ssl: { ca_file: ca_file })

        expect(conn.get('/test').status).to eq(200)
        expect(heads.pop[/^Proxy-Authorization: Basic (\S+)/i, 1].unpack1('m')).to eq('us:er:p@ss word')
      end
    end

    it 'raises ConnectionFailed when the proxy Faraday gives can not be reached' do
      expect { connection(http_url, proxy: 'http://127.0.0.1:1').get('/test') }.to raise_error(Faraday::ConnectionFailed)
    end

    it 'does not let no_proxy in the environment bypass the proxy Faraday gives' do
      original = ENV.to_h.slice('no_proxy', 'NO_PROXY')
      ENV['no_proxy'] = ENV['NO_PROXY'] = 'localhost'

      with_connect_proxy do |proxy, heads|
        conn = connection(https_url, proxy: "http://#{proxy}", ssl: { ca_file: ca_file })

        expect(conn.get('/test').status).to eq(200)
        expect(heads.pop(timeout: 1)).to start_with("CONNECT localhost:#{HTTPS_PORT}")
      end
    ensure
      %w[no_proxy NO_PROXY].each { |name| original.key?(name) ? ENV[name] = original[name] : ENV.delete(name) }
    end

    it 'does not let libcurl pick a proxy from the environment by itself' do
      original = ENV.to_h.slice('http_proxy', 'HTTP_PROXY')
      ENV['http_proxy'] = ENV['HTTP_PROXY'] = 'http://127.0.0.1:1'
      Faraday.ignore_env_proxy = true

      expect(connection.get('/test').status).to eq(200)
    ensure
      Faraday.ignore_env_proxy = false
      %w[http_proxy HTTP_PROXY].each { |name| original.key?(name) ? ENV[name] = original[name] : ENV.delete(name) }
    end

    it 'keeps a proxy set by the configuration block when Faraday has none' do
      conn = connection { |session| session.proxy = 'http://127.0.0.1:1' }

      expect { conn.get('/test') }.to raise_error(Faraday::ConnectionFailed)
    end
  end

  describe 'sessions' do
    it 'calls the configuration block once, and keeps the connection alive between requests' do
      configured = []
      conn = connection { |session| configured << session }

      client_ports = Array.new(3) { readback(conn.get('/test').body).client_port }

      expect(configured.size).to eq(1)
      expect(client_ports.uniq.size).to eq(1)
    end

    it 'serves several threads at once, each request with a Session of its own' do
      configured = Queue.new
      conn = connection { |session| configured << session }

      statuses = Array.new(4) { Thread.new { conn.get('/timeout?millis=300').status } }.map(&:value)

      expect(statuses).to eq([200] * 4)
      expect(configured.size).to eq(4)
    end

    it 'overlaps requests from fibers under a Fiber scheduler' do
      started = monotonic

      statuses = Async do |task|
        Array.new(4) { task.async { conn.get('/timeout?millis=1000').status } }.map(&:wait)
      end.wait

      expect(statuses).to eq([200] * 4)
      expect(monotonic - started).to be < 3
    end

    it 'keeps no more idle Sessions than max_idle_sessions' do
      configured = Queue.new
      conn = Faraday.new(http_url) { |f| f.adapter(:patron, max_idle_sessions: 1) { |session| configured << session } }
      burst = -> { Array.new(3) { Thread.new { conn.get('/timeout?millis=300') } }.each(&:join) }

      burst.call
      burst.call

      # The second burst finds one idle Session, and makes two more
      expect(configured.size).to eq(5)
    end

    it 'is usable after #close' do
      conn.get('/test')
      conn.close

      expect(conn.get('/test').status).to eq(200)
    end
  end
end
