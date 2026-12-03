# frozen_string_literal: true

module Faraday
  class Adapter
    # The Faraday adapter for Patron, used with `f.adapter :patron` after `require "faraday/patron"`.
    # A block given to `f.adapter` is called with every new Patron::Session, for any setting Faraday has
    # no option for; what Faraday sets explicitly wins over it.
    #
    # A Session performs one request at a time, so the adapter keeps a pool of them, which makes a
    # Faraday connection usable from several threads and fibers at once. Each Session keeps its
    # connections alive, and its cookies when the block turns them on.
    #
    # Sessions are set up to behave like Faraday's Net::HTTP adapter: no redirects, 60 second open and
    # read timeouts (the read timeout bounds the wait for each piece of the response, not the whole
    # transfer), a decompressed body, and no proxy other than the one Faraday gives. See the README for
    # how the `ssl` options map onto libcurl, and for what needs a Patron newer than 1.1.
    class Patron < Faraday::Adapter
      DEFAULT_OPEN_TIMEOUT = 60
      DEFAULT_READ_TIMEOUT = 60
      # Idle Sessions kept for reuse; `f.adapter :patron, max_idle_sessions: 32` for more
      DEFAULT_MAX_IDLE_SESSIONS = 8

      # The libcurl codes of a failed TLS handshake or certificate check (see libcurl-errors(3))
      SSL_CURL_CODES = [35, 53, 54, 58, 59, 60, 64, 66, 77, 80, 82, 83, 90, 91, 98].freeze
      # CURLE_SEND_ERROR and CURLE_RECV_ERROR are TLS errors when TLS says so. Under TLS 1.3 a server
      # refuses a client certificate after the client's side of the handshake is done, on the first read
      SEND_RECV_CURL_CODES = [55, 56].freeze
      TLS_LAYER_ERROR_RE = /SSL routines|\balert\b|\bTLS\b/i

      STATUS_LINE_RE = /\A\S+\s+\d{3}\s*(.*?)\s*\z/m
      CHARSET_RE = /;\s*charset\s*=\s*"?([^";\s]+)/i

      # Request options that only a Patron newer than 1.1 has, with the Faraday option that needs each.
      # Patron 1.1 ignores options it does not know, and without these a request would trust the
      # system CAs, or present no client certificate
      PATRON_FEATURES = {
        verify_hostname: 'ssl.verify_hostname = false',
        cert_directory_path: 'ssl.ca_path, or a directory as ssl.cert_store',
        cert_bundle: 'PEM text as ssl.cert_store',
        cert_store: 'an OpenSSL::X509::Store as ssl.cert_store',
        client_cert: 'ssl.client_cert as an object or PEM text',
        client_key: 'ssl.client_key as an object or PEM text'
      }.freeze

      # cacert in Patron 1.1, which does not have the new name; the old one warns in later Patrons
      CERT_BUNDLE_PATH = ::Patron::Session.method_defined?(:cert_bundle_path=) ? :cert_bundle_path : :cacert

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

      # Yields a Session from the pool, and takes it back afterwards. Without a block the caller
      # gets one to keep
      def connection(env)
        session = @sessions_lock.synchronize { @idle_sessions.pop } || build_connection(env)
        return session unless block_given?

        begin
          yield session
        ensure
          @sessions_lock.synchronize { @idle_sessions.push(session) if @idle_sessions.size < @max_idle_sessions }
        end
      end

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

      # Lets go of the idle Sessions and their connections. The adapter can still be used
      def close
        @sessions_lock.synchronize { @idle_sessions.clear }
      end

      private

      def perform(session, env)
        headers = request_headers(session, env)
        options = request_options(session, env, headers)
        transfer(session, env, headers, options)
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
        return perform_streaming(session, env, headers, options, decoding) if env.stream_response?

        response = session.request(env.method, env.url.to_s, headers, **options)
        head, decoded = response_headers(response, decoding)
        head['Content-Length'] = response.body.bytesize.to_s if decoded
        body = encoded_body(response.body, head)
        save_response(env, response.status, body, head, reason_phrase(response.status_line))
      end

      # The env gets the status and the headers before the body arrives, for on_data to look at
      def perform_streaming(session, env, headers, options, decoding)
        on_data = env.request.on_data
        received = 0
        head = decoded = nil
        stats = session.stream(env.method, env.url.to_s, headers, **options) do |stream|
          head, decoded = response_headers(stream, decoding)
          env.status = stream.status
          env.reason_phrase = reason_phrase(stream.status_line)
          env.response_headers = head.dup
          stream.each { |chunk| on_data.call(chunk, received += chunk.bytesize, env) }
        end
        on_data.call(+'', 0, env) if received.zero?
        head['Content-Length'] = received.to_s if decoded
        save_response(env, stats.status, +'', head, reason_phrase(stats.status_line))
      end

      # Patron merges the Session's headers under the request's by exact name, so a request header takes
      # the spelling of a Session header that differs only in case, to replace it. libcurl sends headers
      # as they are, so a CR or LF would start another one; Net::HTTP refuses those too
      def request_headers(session, env)
        session_names = session.headers.keys.to_h { |name| [name.to_s.downcase, name] }
        env.request_headers.to_hash.to_h do |name, value|
          raise ArgumentError, "header #{name} has a CR or LF in it" if "#{name}#{value}".match?(/[\r\n]/)

          [session_names.fetch(name.to_s.downcase, name), value]
        end
      end

      # Only what Faraday sets explicitly, so that the Session's settings stay in force for the rest
      def request_options(session, env, headers)
        options = {}
        unless env.body.nil?
          options[:data] = env.body
          # libcurl would give a body without a Content-Type the form type; an empty header is not sent
          headers['Content-Type'] = '' unless [headers, session.headers].any? { |h| header?(h, 'Content-Type') }
        end

        request = env.request
        if (open_timeout = request_timeout(:open, request))
          options[:connect_timeout] = open_timeout
        end
        if (read_timeout = request_timeout(:read, request))
          # nil is Patron's "no limit", where Faraday follows libcurl in using 0
          options[:read_timeout] = read_timeout.to_f.positive? ? read_timeout : nil
        end

        if request.proxy
          options[:proxy] = proxy_url(request.proxy)
        elsif session.proxy.nil?
          # Faraday has read the proxy variables of the environment already; this stops libcurl doing it
          options[:proxy] = ''
        end

        # A byte range of the compressed body can not be decompressed
        options[:automatic_content_encoding] = false if header?(headers, 'Range')

        ssl_options(env.ssl, options) if env.url.scheme == 'https' && env.ssl
        check_patron_features(options)
        options
      end

      def header?(headers, name)
        headers.any? { |key, _| key.to_s.casecmp?(name) }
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

      # verify_mode wins over verify, as with Net::HTTP. 0 is OpenSSL::SSL::VERIFY_NONE
      def insecure?(ssl)
        ssl.verify_mode ? ssl.verify_mode.zero? : ssl.verify == false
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

      # A String is a path, unless it is the certificate or key itself
      def client_cert(cert, options)
        return if cert.nil?
        return options[:ssl_cert] = cert.to_s if (cert.is_a?(String) || cert.is_a?(Pathname)) && !pem?(cert)

        options[:client_cert] = cert.is_a?(String) ? cert : cert.to_pem
        options[:ssl_cert_type] = 'PEM'
      end

      def client_key(key, options)
        if key.is_a?(String) || key.is_a?(Pathname)
          pem?(key) ? options[:client_key] = key : options[:ssl_key] = key.to_s
        elsif key
          options[:client_key] = key.private_to_pem
        end
      end

      def pem?(value)
        value.is_a?(String) && value.include?('-----BEGIN ')
      end

      # :TLS1_2, 'TLSv1_2' or OpenSSL::SSL::TLS1_2_VERSION (0x0303) and the like
      def tls_version(version)
        minor = version - 0x0301 if version.is_a?(Integer)
        minor ||= Regexp.last_match(1).to_i if version.to_s.upcase =~ /\ATLSV?1(?:_([0-3]))?\z/
        raise ArgumentError, "Unsupported TLS version #{version.inspect}" unless (0..3).cover?(minor)

        "TLSv1_#{minor}"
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

      # The headers, with the casing Utils::Headers gives them, and whether the body was decompressed.
      # The headers describe the compressed body then, so Content-Encoding goes and Content-Length is
      # left to the caller, as with Net::HTTP
      def response_headers(response, decoding)
        head = Utils::Headers.new.update(response.headers.to_h)
        return [head, false] unless decoding && decoded?(response.status, head)

        head.delete('Content-Encoding')
        [head, !head.delete('Content-Length').nil?]
      end

      # libcurl decompresses with automatic_content_encoding, which Patron also turns on for a request
      # that accepts gzip
      def decoding?(session, env, options, headers)
        return false if env.method == :head

        options.fetch(:automatic_content_encoding) { session.automatic_content_encoding } ||
          headers.any? { |name, value| name.to_s.casecmp?('Accept-Encoding') && value.to_s.include?('gzip') }
      end

      # A 204 or a 304 has no body, and the headers of a 304 describe the one stored elsewhere
      def decoded?(status, head)
        return false if status < 200 || status == 204 || status == 304

        encoding = head['Content-Encoding'] or return false
        !encoding.split(',').all? { |e| e.strip.casecmp?('identity') }
      end

      # Tagged with the charset the Content-Type names, as Net::HTTP does; binary for none or one Ruby
      # does not know
      def encoded_body(body, headers)
        charset = headers['Content-Type'].to_s[CHARSET_RE, 1]
        return body if body.nil? || body.empty? || charset.nil?

        body.dup.force_encoding(Encoding.find(charset))
      rescue ArgumentError
        body
      end

      def reason_phrase(status_line)
        phrase = status_line.to_s[STATUS_LINE_RE, 1]
        phrase unless phrase.nil? || phrase.empty?
      end

      # Patron::CertificateVerificationError is what a Session#cert_store raises; Patron 1.1 does not have it
      def ssl_error?(error)
        (defined?(::Patron::CertificateVerificationError) && error.is_a?(::Patron::CertificateVerificationError)) ||
          SSL_CURL_CODES.include?(error.curl_code) ||
          (SEND_RECV_CURL_CODES.include?(error.curl_code) && error.message.match?(TLS_LAYER_ERROR_RE))
      end
    end
  end
end
