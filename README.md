# Faraday Patron adapter

This gem is a [Faraday][faraday] adapter for the [Patron][patron] library.
Faraday is an HTTP client library that provides a common interface over many adapters.
Every adapter is defined into its own gem. This gem defines the adapter for Patron.

## Installation

Add these lines to your application's Gemfile:

```ruby
gem 'faraday-patron'
```

And then execute:

    $ bundle install

Or install them yourself as:

    $ gem install faraday-patron

## Usage

The adapter needs Faraday 2 and Patron 1.3 or newer:

```ruby
require 'faraday/patron'

conn = Faraday.new('https://example.com') do |f|
  f.adapter :patron do |session|
    # Optional: anything a Patron::Session can do that Faraday has no option for
    session.http_version = 'HTTPv2_TLS'
  end
end
```

The block is called with every new Patron session, and what Faraday sets on the connection or the
request wins over it. The adapter keeps a pool of sessions (up to 8 idle ones, or `max_idle_sessions:`
given to `f.adapter`), so a connection can be shared by threads and fibers, and connections are kept
alive. `on_data` gets the body as it arrives, with the status and headers already in the env.

Otherwise it behaves like Faraday's default Net::HTTP adapter: no redirects, `open_timeout` and
`read_timeout` of 60 seconds (the read timeout bounds the wait for each piece of the response, not the
whole transfer), a decompressed body, and only the proxy Faraday gives. Not supported: `ssl.max_version`,
`ssl.hostname`, `ssl.verify_depth`, `write_timeout`, `bind` and parallel requests. A
Content-Encoding libcurl doesn't know fails the request; for servers that send one, turn
`automatic_content_encoding` off in the block and leave gzip out of the request's Accept-Encoding,
since Patron has libcurl decompress whenever that asks for gzip.

### SSL options

| Faraday option | Takes | Becomes in Patron |
|---|---|---|
| `verify: false`, `verify_mode: OpenSSL::SSL::VERIFY_NONE` | | `insecure` - nothing is verified |
| `verify_hostname: false` | | `verify_hostname = false` - the CA is still verified |
| `ca_file` | path of a PEM bundle of CA certificates | `cert_bundle_path` |
| `ca_path` | path of a directory of hashed CA certificates (`openssl rehash`) | `cert_directory_path` |
| `cert_store` | an `OpenSSL::X509::Store` | `cert_store` |
| `client_cert`, `client_key` | an OpenSSL object, PEM text, or the path of a PEM file; `client_cert` may also be an Array of a certificate and its chain | `client_cert`/`client_key`, or `ssl_cert`/`ssl_key` for a path |
| `ciphers` | a cipher String in the format of libcurl's TLS backend, or an Array of them; with OpenSSL it covers TLS 1.2 and older | `ciphers` |
| `min_version` (or `version`) | `:TLS1_2`, `'TLSv1_3'`, `OpenSSL::SSL::TLS1_2_VERSION` and the like; `'SSLv23'` is any | `ssl_version`, a minimum |

The CAs given replace the system ones, and `ca_file` and `ca_path` win over `cert_store`. libcurl takes
PEM only: `OpenSSL::X509::Certificate.new(der).to_pem` converts DER. `verify: true` checks the host
name as well, unless `verify_hostname: false` says otherwise.

Prefer `ca_file` or `ca_path`. A `cert_store` works, for CRLs or a `verify_callback`, but libcurl can't
use one: Patron checks every connection against it before
sending the request, so such requests never reuse a connection, and a client certificate is presented
before the server has been checked. A store that refuses the server raises `Faraday::SSLError`.

## Development

After checking out the repo, run `bin/setup` to install dependencies. Then, run `bin/test` to run the tests. You can also run `bin/console` for an interactive prompt that will allow you to experiment.

The specs start Puma servers of their own. CI also runs Faraday's own integration specs with Patron as the default adapter, against httpbin and
two proxies. Locally that needs Docker:

    $ docker compose -f spec/faraday_integration/compose.yml run --rm specs

To release a new version, update the version number in `version.rb`, and then run `bundle exec rake release`, which will create a git tag for the version, push git commits and tags, and push the `.gem` file to [rubygems.org](rubygems).

## Contributing

Bug reports and pull requests are welcome on [GitHub][repo].

## License

The gem is available as open source under the terms of the [license][license].

## Code of Conduct

Everyone interacting in the Faraday Patron adapter project's codebase, issue trackers, chat rooms and mailing lists is expected to follow the [code of conduct][code-of-conduct].

[faraday]: https://github.com/lostisland/faraday
[patron]: https://github.com/toland/patron
[rubygems]: https://rubygems.org
[repo]: https://github.com/lostisland/faraday-patron
[license]: https://github.com/lostisland/faraday-patron/blob/main/LICENSE.md
[code-of-conduct]: https://github.com/lostisland/faraday-patron/blob/main/CODE_OF_CONDUCT.md
