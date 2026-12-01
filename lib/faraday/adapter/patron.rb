# frozen_string_literal: true

module Faraday
  class Adapter
    # The Faraday adapter for Patron. Register it by requiring `faraday/patron`, then pick it with
    # `f.adapter :patron`:
    #
    #   require "faraday/patron"
    #
    #   conn = Faraday.new("https://example.com") do |f|
    #     f.adapter :patron do |session|
    #       # Any Patron::Session setting Faraday has no option for
    #       session.http_version = "HTTPv2_TLS"
    #     end
    #   end
    #
    # Connections are kept alive between requests. A Patron::Session performs one request at a time,
    # so the adapter keeps a pool of them: a request takes an idle Session or makes a new one, and
    # gives it back when it is done. A Faraday connection can be shared by threads and by fibers,
    # each request having a Session of its own. Under a Fiber scheduler requests yield to it while
    # they wait for the network.
    #
    # The block given to `f.adapter` is called with every new Session, before it is used, and sets
    # the defaults for the requests made with it. Whatever the Faraday request or connection sets
    # explicitly (timeouts, proxy, SSL options) takes precedence over it.
    #
    # What the adapter changes from a plain Patron::Session, so that it behaves like the default
    # Net::HTTP adapter does:
    #
    # * redirects are not followed (`max_redirects` is 0): following them is the job of a middleware
    # * there is no timeout for the whole transfer. `open_timeout` (60 seconds unless set) bounds
    #   connecting, and `read_timeout` (60 seconds unless set) bounds the wait for each next piece
    #   of the response, like Net::HTTP's do. `timeout` sets both
    # * the response body is decompressed (`automatic_content_encoding`), and its Content-Encoding
    #   header removed, unless the request asks for a byte range
    # * a request body without a Content-Type header is sent without one, where libcurl would say
    #   it is a form
    # * no proxy is used unless Faraday says so. Faraday reads `http_proxy`, `https_proxy` and
    #   `no_proxy` itself, and libcurl would otherwise read them a second time and disregard
    #   `Faraday.ignore_env_proxy`
    #
    # * the response body is tagged with the charset its Content-Type names
    #
    # A Content-Encoding libcurl does not know fails the request with ConnectionFailed, where Net::HTTP
    # hands over the encoded body: turn `automatic_content_encoding` off in the block for such servers.
    # A timeout while connecting raises TimeoutError, as with most adapters other than Net::HTTP's.
    # Cookies, when the block turns them on, are kept per Session, and so per pooled connection.
    #
    # `ssl.cert_store` can be what libcurl takes natively: the path of a PEM bundle of CA certificates,
    # the path of a directory of them (hashed, as `openssl rehash` leaves it), or the PEM text of the
    # bundle. That is the way to go when you have the CAs at hand, and the same as `ca_file`/`ca_path`.
    #
    # An OpenSSL::X509::Store works too, if you really have to: it becomes the Session's
    # Patron::Session#cert_store, which costs an extra handshake per host (see there). With `ca_file`
    # or `ca_path` given as well those are used and the store is not.
    #
    # Some SSL options need a Patron newer than 1.1 (see PATRON_FEATURES). With an older one a request
    # using them raises Faraday::Error rather than being sent with the option left out.
    #
    # Not supported: `ssl.max_version`, `ssl.ciphers`, `ssl.hostname`, `ssl.verify_depth`,
    # `request.write_timeout`, `request.bind` and parallel requests.
    class Patron < Faraday::Adapter
      DEFAULT_OPEN_TIMEOUT = 60
      DEFAULT_READ_TIMEOUT = 60

      # The libcurl codes of a failed TLS handshake or certificate check
      SSL_CURL_CODES = [
        35, # CURLE_SSL_CONNECT_ERROR
        53, # CURLE_SSL_ENGINE_NOTFOUND
        54, # CURLE_SSL_ENGINE_SETFAILED
        58, # CURLE_SSL_CERTPROBLEM
        59, # CURLE_SSL_CIPHER
        60, # CURLE_PEER_FAILED_VERIFICATION
        64, # CURLE_USE_SSL_FAILED
        66, # CURLE_SSL_ENGINE_INITFAILED
        77, # CURLE_SSL_CACERT_BADFILE
        80, # CURLE_SSL_SHUTDOWN_FAILED
        82, # CURLE_SSL_CRL_BADFILE
        83, # CURLE_SSL_ISSUER_ERROR
        90, # CURLE_SSL_PINNEDPUBKEYNOTMATCH
        91, # CURLE_SSL_INVALIDCERTSTATUS
        98  # CURLE_SSL_CLIENTCERT
      ].freeze

      # Under TLS 1.3 the server checks the client certificate after the handshake has completed on
      # the client's side, so a refused certificate arrives as an alert, or as the connection closing,
      # on the first read. Errors of the TLS layer on a read or a write are SSL errors, as they are
      # with Net::HTTP; a connection reset underneath is not. OpenSSL's own errors name "SSL routines"
      CURLE_SEND_ERROR = 55
      CURLE_RECV_ERROR = 56
      TLS_LAYER_ERROR_RE = /SSL routines|\balert\b|\bTLS\b/i

      TLS_VERSIONS = {
        'TLS1' => 'TLSv1_0', 'TLS1_0' => 'TLSv1_0', 'TLSV1' => 'TLSv1_0', 'TLSV1_0' => 'TLSv1_0',
        'TLS1_1' => 'TLSv1_1', 'TLSV1_1' => 'TLSv1_1',
        'TLS1_2' => 'TLSv1_2', 'TLSV1_2' => 'TLSv1_2',
        'TLS1_3' => 'TLSv1_3', 'TLSV1_3' => 'TLSv1_3'
      }.freeze

      STATUS_LINE_RE = /\A\S+\s+\d{3}\s*(.*?)\s*\z/m
      CHARSET_RE = /;\s*charset\s*=\s*"?([^";\s]+)/i

      # Idle Sessions kept for reuse. Each one holds its own connections, so a burst of concurrent
      # requests does not leave as many Sessions behind. `f.adapter :patron, max_idle_sessions: 32`
      DEFAULT_MAX_IDLE_SESSIONS = 8

      # Request options that only a Patron newer than 1.1 has, with the Faraday option that needs each.
      # Patron 1.1 ignores an option it does not know, and leaving out one of these would make the
      # request trust the system CAs, or present no client certificate
      PATRON_FEATURES = {
        verify_hostname: 'ssl.verify_hostname = false',
        cert_directory_path: 'ssl.ca_path, or a directory as ssl.cert_store',
        cert_bundle: 'PEM text as ssl.cert_store',
        cert_store: 'an OpenSSL::X509::Store as ssl.cert_store',
        client_cert: 'ssl.client_cert as an object or PEM text',
        client_key: 'ssl.client_key as an object or PEM text'
      }.freeze

      # The path of a CA bundle: cert_bundle_path since Patron renamed it, cacert in Patron 1.1, where the
      # new name does not exist and the old one would warn
      CERT_BUNDLE_PATH = ::Patron::Session.method_defined?(:cert_bundle_path=) ? :cert_bundle_path : :cacert

      # Raised by Patron when a Session#cert_store refuses the server. Patron 1.1 does not have it
      CERTIFICATE_VERIFICATION_ERROR =
        if defined?(::Patron::CertificateVerificationError)
          ::Patron::CertificateVerificationError
        else
          Class.new(StandardError)
        end

      def initialize(app = nil, opts = {}, &)
        super
        @max_idle_sessions = @connection_options.fetch(:max_idle_sessions, DEFAULT_MAX_IDLE_SESSIONS)
        @idle_sessions = []
        @sessions_lock = Mutex.new
      end

      def call(env)
        super
        connection(env) { |session| perform(session, env) }
        @app.call(env)
      end

      # Yields a Session from the pool, or returns one that the caller then owns
      #
      # @param env [Faraday::Env]
      # @return [Patron::Session, Object] the Session, or what the block returned
      def connection(env)
        session = @sessions_lock.synchronize { @idle_sessions.pop } || build_connection(env)
        return session unless block_given?

        begin
          yield session
        ensure
          @sessions_lock.synchronize { @idle_sessions.push(session) if @idle_sessions.size < @max_idle_sessions }
        end
      end

      # Makes a Session with the adapter's defaults and the configuration block applied
      #
      # @param _env [Faraday::Env]
      # @return [Patron::Session]
      def build_connection(_env)
        session = ::Patron::Session.new(
          max_redirects: 0,
          timeout: 0,
          connect_timeout: DEFAULT_OPEN_TIMEOUT,
          read_timeout: DEFAULT_READ_TIMEOUT,
          automatic_content_encoding: true
        )
        # Faraday sends a User-Agent of its own, and one a request removes should stay removed
        session.headers.delete('User-Agent')
        @config_block&.call(session)
        session
      end

      # Lets go of the idle Sessions, and with them of their connections. Sessions in use at the time go
      # back to the pool when their request is done. The adapter can still be used
      def close
        @sessions_lock.synchronize { @idle_sessions.clear }
      end

      private

      def perform(session, env)
        headers = request_headers(session, env)
        options = request_options(session, env, headers)
        transfer(session, env, headers, options)
      rescue CERTIFICATE_VERIFICATION_ERROR => e
        raise Faraday::SSLError, e
      rescue ::Patron::TimeoutError => e
        raise Faraday::TimeoutError, e
      rescue ::Patron::Aborted, ::Patron::TooManyRedirects => e
        raise Faraday::Error, e
      rescue ::Patron::Error => e
        raise Faraday::SSLError, e if ssl_error?(e)

        raise Faraday::ConnectionFailed, e
      end

      def transfer(session, env, headers, options)
        decoding = decoding?(session, env, options, headers)
        if env.stream_response?
          perform_streaming(session, env, headers, options, decoding)
        else
          response = session.request(env.method, env.url.to_s, headers, **options)
          head = response_headers(response, decoding)
          head['Content-Length'] = response.body.bytesize.to_s if decoded?(response.status, response.headers,
                                                                           decoding) && head.delete('Content-Length')
          save_response(env, response.status, encoded_body(response.body, head), head,
                        reason_phrase(response.status_line))
        end
      end

      # The head is given to the env before the body arrives, so that an on_data callback can look at
      # the status and the headers, which it gets as its third argument
      def perform_streaming(session, env, headers, options, decoding)
        on_data = env.request.on_data
        received = 0
        head = content_length = nil
        stats = session.stream(env.method, env.url.to_s, headers, **options) do |stream|
          head = response_headers(stream, decoding)
          # The length of the decompressed body is only known once it has all arrived
          content_length = head.delete('Content-Length') if decoded?(stream.status, stream.headers, decoding)
          env.status = stream.status
          env.reason_phrase = reason_phrase(stream.status_line)
          env.response_headers = Utils::Headers.new.update(head)
          stream.each do |chunk|
            received += chunk.bytesize
            on_data.call(chunk, received, env)
          end
        end
        on_data.call(+'', 0, env) if received.zero?
        head['Content-Length'] = received.to_s if content_length
        save_response(env, stats.status, +'', head, reason_phrase(stats.status_line))
      end

      # Patron merges the Session's headers under the request's, by exact name. A Faraday header that only
      # differs in case from one in the Session takes the Session's spelling, so that it replaces it
      # instead of both being sent
      # libcurl sends a header as it is given, so a CR or LF in one would end it and start another;
      # Net::HTTP refuses those too
      def request_headers(session, env)
        session_names = session.headers.keys.to_h { |name| [name.to_s.downcase, name] }
        env.request_headers.to_hash.to_h do |name, value|
          raise ArgumentError, "header #{name} has a CR or LF in it" if "#{name}#{value}".match?(/[\r\n]/)

          [session_names.fetch(name.to_s.downcase, name), value]
        end
      end

      # Only what Faraday sets explicitly is passed, so that the Session's own settings (the adapter's
      # defaults, and what the configuration block changed) stay in force for everything else
      def request_options(session, env, headers)
        options = {}
        unless env.body.nil?
          options[:data] = env.body
          # libcurl gives a request body without a Content-Type the form type, which Net::HTTP no longer
          # does: an empty header stops it, and is not sent
          unless [headers, session.headers].any? { |h| h.any? { |name, _| name.to_s.casecmp?('Content-Type') } }
            headers['Content-Type'] = ''
          end
        end

        request = env.request
        if (open_timeout = request_timeout(:open, request))
          options[:connect_timeout] = open_timeout
        end
        if (read_timeout = request_timeout(:read, request))
          # Patron takes nil for "no limit", where libcurl's convention for its own timeouts is 0
          options[:read_timeout] = read_timeout.to_f.positive? ? read_timeout : nil
        end

        if request.proxy
          options[:proxy] = proxy_url(request.proxy)
        elsif session.proxy.nil?
          # An empty proxy stops libcurl from reading the proxy environment variables on its own
          options[:proxy] = ''
        end

        # Decompressing a byte range would fail, since it is a piece of the compressed body
        options[:automatic_content_encoding] = false if headers.any? { |name, _| name.to_s.casecmp?('Range') }

        ssl_options(env.ssl, options) if env.url.scheme == 'https' && env.ssl
        check_patron_features(options)
        options
      end

      def check_patron_features(options)
        options.each_key do |name|
          next unless PATRON_FEATURES.key?(name) && !::Patron::Session.method_defined?(:"#{name}=")

          raise Faraday::Error, "#{PATRON_FEATURES.fetch(name)} needs a newer Patron than #{::Patron::VERSION}"
        end
      end

      def ssl_options(ssl, options)
        if insecure?(ssl)
          options[:insecure] = true
        else
          options[:insecure] = false if ssl.verify_mode || ssl.verify == true
          options[:verify_hostname] = false if ssl.verify_hostname == false
          ca_options(ssl, options)
        end

        client_cert(ssl.client_cert, options)
        client_key(ssl.client_key, options)

        version = ssl.min_version || ssl.version
        options[:ssl_version] = tls_version(version) if version
      end

      # verify_mode wins over verify, as with Net::HTTP
      def insecure?(ssl)
        ssl.verify_mode ? verify_none?(ssl.verify_mode) : ssl.verify == false
      end

      # ca_file and ca_path win over cert_store. A store is the Session's cert_store; a path or PEM text
      # goes to libcurl, PEM text from memory and a directory as its CA path
      def ca_options(ssl, options)
        options[CERT_BUNDLE_PATH] = ssl.ca_file.to_s if ssl.ca_file
        options[:cert_directory_path] = ssl.ca_path.to_s if ssl.ca_path
        store = ssl.cert_store
        return if store.nil? || ssl.ca_file || ssl.ca_path

        if !store.is_a?(String) && !store.is_a?(Pathname)
          options[:cert_store] = store
        elsif pem?(store)
          options[:cert_bundle] = store
        elsif File.directory?(store)
          options[:cert_directory_path] = store.to_s
        elsif File.file?(store)
          options[CERT_BUNDLE_PATH] = store.to_s
        else
          raise ArgumentError, "ssl.cert_store #{store.to_s.inspect} is neither a CA bundle, nor a directory of CAs, " \
                               'nor PEM text'
        end
      end

      def verify_none?(verify_mode)
        defined?(OpenSSL::SSL::VERIFY_NONE) && verify_mode == OpenSSL::SSL::VERIFY_NONE
      end

      # A String is a path, unless it is the certificate itself. Certificates and keys in memory go to
      # libcurl as they are, without a temporary file
      def client_cert(cert, options)
        case cert
        when nil
          nil
        when String, Pathname
          if pem?(cert)
            options[:client_cert] = cert.to_s
            options[:ssl_cert_type] = 'PEM'
          else
            options[:ssl_cert] = cert.to_s
          end
        else
          options[:client_cert] = cert.to_pem
          options[:ssl_cert_type] = 'PEM'
        end
      end

      def client_key(key, options)
        case key
        when nil
          nil
        when String, Pathname
          pem?(key) ? options[:client_key] = key.to_s : options[:ssl_key] = key.to_s
        else
          options[:client_key] = key.respond_to?(:private_to_pem) ? key.private_to_pem : key.to_pem
        end
      end

      def pem?(value)
        value.is_a?(String) && value.include?('-----BEGIN ')
      end

      def tls_version(version)
        if version.is_a?(Integer)
          # OpenSSL::SSL::TLS1_2_VERSION and friends: 0x0301 is TLS 1.0
          return "TLSv1_#{version - 0x0301}" if (0x0301..0x0304).cover?(version)

          raise ArgumentError, "Unsupported TLS version #{version.inspect}"
        end

        TLS_VERSIONS.fetch(version.to_s.upcase.delete_prefix(':')) do
          raise ArgumentError, "Unsupported TLS version #{version.inspect}"
        end
      end

      # Faraday has unescaped the credentials, and libcurl unescapes those in a proxy URL
      def proxy_url(proxy)
        uri = proxy.uri.dup
        if proxy.user
          uri.user = escape_userinfo(proxy.user)
          uri.password = proxy.password && escape_userinfo(proxy.password)
        end
        uri.to_s
      end

      def escape_userinfo(value)
        URI.encode_www_form_component(value).gsub('+', '%20')
      end

      # The headers as a Faraday::Utils::Headers takes them, which gives them their usual casing so that
      # they can be deleted from by name. When libcurl has decompressed the body the headers still
      # describe the compressed one, so Content-Encoding goes; Net::HTTP does the same
      def response_headers(response, decoding)
        headers = Utils::Headers.new.update(response.headers.to_h)
        headers.delete('Content-Encoding') if decoded?(response.status, response.headers, decoding)
        headers
      end

      # libcurl decompresses with automatic_content_encoding, and Patron also turns that on when the
      # request has an Accept-Encoding that includes gzip
      def decoding?(session, env, options, headers)
        return false if env.method == :head

        options.fetch(:automatic_content_encoding) { session.automatic_content_encoding } ||
          headers.any? { |name, value| name.to_s.casecmp?('Accept-Encoding') && value.to_s.include?('gzip') }
      end

      # A 304 or a 204 has no body that could have been decompressed, and its headers describe the
      # representation stored elsewhere, so they stay as they are
      # Patron 1.1 gives the headers as a Hash keyed by the name as the server spelled it
      def decoded?(status, headers, decoding)
        return false unless decoding
        return false if status < 200 || status == 204 || status == 304

        encoding = headers.find { |name, _| name.to_s.casecmp?('Content-Encoding') }&.last
        !encoding.nil? && !Array(encoding).all? { |e| e.to_s.strip.casecmp?('identity') }
      end

      # Tagged with the charset the Content-Type names, as Net::HTTP does; binary when there is none or
      # Ruby does not know it
      def encoded_body(body, headers)
        return body if body.nil? || body.empty?

        charset = headers['Content-Type'].to_s[CHARSET_RE, 1] or return body
        encoding = Encoding.find(charset)
        body.encoding == encoding ? body : body.dup.force_encoding(encoding)
      rescue ArgumentError
        body
      end

      def reason_phrase(status_line)
        phrase = status_line.to_s[STATUS_LINE_RE, 1]
        phrase unless phrase.nil? || phrase.empty?
      end

      def ssl_error?(error)
        SSL_CURL_CODES.include?(error.curl_code) ||
          ([CURLE_SEND_ERROR, CURLE_RECV_ERROR].include?(error.curl_code) && error.message.match?(TLS_LAYER_ERROR_RE))
      end
    end
  end
end
