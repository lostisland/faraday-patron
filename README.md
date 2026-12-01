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
  f.adapter :patron
end
```

or `Faraday.default_adapter = :patron` to use it everywhere. Connections are kept alive between
requests, and one Faraday connection can be shared by threads and fibers: the adapter keeps a pool
of Patron sessions and each request takes one of its own. Streaming with `on_data` hands over the body
as it arrives, and the callback gets the env with the status and the headers already in it.

The adapter behaves like Faraday's default Net::HTTP adapter does: it does not follow redirects,
`open_timeout` and `read_timeout` are 60 seconds unless set (the read timeout bounds the wait for
each next piece of the response, not the whole transfer), the body is decompressed, and a proxy is
only used when Faraday says so - Faraday reads `http_proxy` and friends itself. Anything else a
`Patron::Session` can do goes in a block, which is called with every new Session:

```ruby
conn = Faraday.new('https://example.com') do |f|
  f.adapter :patron do |session|
    session.http_version = 'HTTPv2_TLS'
    session.download_byte_limit = 50 * 1024 * 1024
  end
end
```

Options Faraday sets on the connection or the request take precedence over the block. Up to 8
idle Sessions are kept (`f.adapter :patron, max_idle_sessions: 32` for more), and cookies, if you
turn them on in the block, are kept per Session.

What the adapter can't do: `ssl.max_version`, `ssl.ciphers`, `write_timeout`, `bind` and parallel
requests. A Content-Encoding libcurl doesn't know fails the request, where Net::HTTP would hand over
the encoded body; turn `automatic_content_encoding` off in the block for servers that send those.

### SSL options

What each of Faraday's `ssl` options takes, and what it becomes in Patron:

| Faraday option | Takes | Becomes |
|---|---|---|
| `verify: false` (or `verify_mode: OpenSSL::SSL::VERIFY_NONE`) | | `insecure = true` - nothing is verified |
| `verify_hostname: false` | | `verify_hostname = false` - the CA is still verified |
| `ca_file` | path of a PEM bundle of CA certificates | `cert_bundle_path` (`cacert` in Patron 1.1) |
| `ca_path` | path of a directory of hashed CA certificates (`openssl rehash`) | `cert_directory_path` |
| `cert_store` | path of a PEM bundle, path of a directory, PEM text, or an `OpenSSL::X509::Store` | `cert_bundle_path`, `cert_directory_path`, `cert_bundle` or `cert_store` - see below |
| `client_cert` | `OpenSSL::X509::Certificate`, PEM text, or the path of a PEM file | `client_cert` (PEM text) or `ssl_cert` (path) |
| `client_key` | `OpenSSL::PKey`, PEM text, or the path of a PEM file | `client_key` (PEM text) or `ssl_key` (path) |
| `min_version` (or `version`) | `:TLS1_2`, `'TLSv1_3'`, `OpenSSL::SSL::TLS1_2_VERSION` and the like | `ssl_version` |

A `cert_store` String is PEM text when it has a `-----BEGIN ` line in it, a directory when there is one
at that path, and a file otherwise - one that does not exist raises `ArgumentError`. DER certificates
are not taken anywhere: libcurl wants PEM, which `OpenSSL::X509::Certificate.new(der).to_pem` gives you.
`max_version`, `ciphers`, `hostname` and `verify_depth` are not supported.

### Trusting your own CAs

Give libcurl the CA certificates the way it takes them natively: a PEM bundle, or a directory of
hashed certificates (as `openssl rehash` or `c_rehash` leaves it). `ssl.cert_store` takes either path,
or the PEM text of a bundle, and `ca_file` and `ca_path` do the same:

```ruby
Faraday.new(url, ssl: { cert_store: '/etc/ssl/private-ca.pem' })     # same as ca_file:
Faraday.new(url, ssl: { cert_store: '/etc/ssl/private-cas' })        # same as ca_path:
Faraday.new(url, ssl: { cert_store: ENV.fetch('PRIVATE_CA_PEM') })   # PEM text, nothing on disk
```

Only these CAs are trusted then, not the system ones. If you build an `OpenSSL::X509::Store` from
files today, pass those files instead - that is the recommended way, and it costs nothing extra.

An `OpenSSL::X509::Store` works too, as a fallback for when you have nothing else. It becomes the
Session's `cert_store`, which costs a TLS handshake of its own per host before the first request (see
[Trusting your own CAs](https://github.com/toland/patron#trusting-your-own-cas) in Patron's README),
and a store that refuses the server raises `Faraday::SSLError`:

```ruby
store = OpenSSL::X509::Store.new
store.add_file('/etc/ssl/private-ca.pem')
store.flags = OpenSSL::X509::V_FLAG_CRL_CHECK
store.add_crl(crl)
Faraday.new(url, ssl: { cert_store: store })
```

If `ca_file` or `ca_path` is given along with a store, those are used and the store is not.

### What needs a newer Patron

A store as `cert_store`, PEM text as `cert_store`, `ca_path`, `verify_hostname: false`, and a client
certificate or key given as an OpenSSL object or PEM text all need the Patron release after 1.1. With
Patron 1.1 such a request raises `Faraday::Error` instead of being sent without the option - which would
mean trusting the system CAs, or presenting no client certificate. With Patron 1.1 the read timeout
also covers connecting and sending the request body.

## Development

After checking out the repo, run `bin/setup` to install dependencies. Then, run `bin/test` to run the tests. You can also run `bin/console` for an interactive prompt that will allow you to experiment.

The specs start Puma servers of their own (HTTP, HTTPS, and HTTPS that wants a client certificate).
To run them against Patron from its repository, for what it has not released yet:

    $ PATRON_GIT=master bundle install
    $ PATRON_GIT=master bundle exec rspec

Besides those, CI runs Faraday's own integration specs - against httpbin, two proxies and an HTTPS
server of their own - with Patron as the default adapter. To run them locally you need Docker:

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
