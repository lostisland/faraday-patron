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

The adapter needs Faraday 2 and Patron 1.1 or newer:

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
`ssl.ciphers`, `ssl.hostname`, `ssl.verify_depth`, `write_timeout`, `bind` and parallel requests. A
Content-Encoding libcurl doesn't know fails the request; turn `automatic_content_encoding` off in the
block for servers that send one. A `no_proxy` in the environment is honoured by libcurl even for a proxy
given to Faraday explicitly.

### SSL options

| Faraday option | Takes | Becomes in Patron |
|---|---|---|
| `verify: false`, `verify_mode: OpenSSL::SSL::VERIFY_NONE` | | `insecure` - nothing is verified |
| `verify_hostname: false` | | `verify_hostname = false` - the CA is still verified |
| `ca_file` | path of a PEM bundle of CA certificates | `cert_bundle_path` (`cacert` in Patron 1.1) |
| `ca_path` | path of a directory of hashed CA certificates (`openssl rehash`) | `cert_directory_path` |
| `cert_store` | any of those two paths, PEM text, or an `OpenSSL::X509::Store` | `cert_bundle_path`, `cert_directory_path`, `cert_bundle` or `cert_store` |
| `client_cert`, `client_key` | an OpenSSL object, PEM text, or the path of a PEM file | `client_cert`/`client_key`, or `ssl_cert`/`ssl_key` for a path |
| `min_version` (or `version`) | `:TLS1_2`, `'TLSv1_3'`, `OpenSSL::SSL::TLS1_2_VERSION` and the like | `ssl_version` |

The CAs given replace the system ones. `ca_file` and `ca_path` win over `cert_store`, and a
`cert_store` path that does not exist raises `ArgumentError`. libcurl takes PEM only:
`OpenSSL::X509::Certificate.new(der).to_pem` converts DER.

Prefer giving your CAs as files or PEM text. An `OpenSSL::X509::Store` works, for CRLs or a
`verify_callback`, but libcurl can't use one: Patron checks every connection against it before
sending the request, so such requests never reuse a connection, and a client certificate is presented
before the server has been checked. A store that refuses the server raises `Faraday::SSLError`.

A store, PEM text, `ca_path`, `verify_hostname: false`, and a client certificate or key given as an
object or PEM text need the Patron release after 1.1. Patron 1.1 silently ignores options it doesn't
know, so the adapter raises `Faraday::Error` for these rather than send the request without them. With
Patron 1.1 the read timeout also covers connecting and sending the body.

## Development

After checking out the repo, run `bin/setup` to install dependencies. Then, run `bin/test` to run the tests. You can also run `bin/console` for an interactive prompt that will allow you to experiment.

The specs start Puma servers of their own. To run them against Patron's unreleased master:

    $ PATRON_GIT=master bundle install
    $ PATRON_GIT=master bundle exec rspec

CI also runs Faraday's own integration specs with Patron as the default adapter, against httpbin and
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
