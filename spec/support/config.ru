# frozen_string_literal: true

require 'json'
require 'zlib'

# Echoes the request back as JSON, for the specs to assert on what arrived (see readback.rb).
# client_port tells connections apart, to see whether one was reused
Echo = proc do |env|
  headers = env.filter_map do |key, value|
    [key.delete_prefix('HTTP_').downcase.tr('_', '-'), [value]] if key.start_with?('HTTP_', 'CONTENT_')
  end
  body = JSON.generate(
    'fullpath' => Rack::Request.new(env).fullpath,
    'request_method' => env['REQUEST_METHOD'],
    'header' => headers.to_h,
    'body_base64' => [env['rack.input'].read].pack('m0'),
    'client_port' => env['puma.socket'].peeraddr[1]
  )
  [200, { 'content-type' => 'application/json', 'content-length' => body.bytesize.to_s }, [body]]
end

Deflate = proc do
  body = Zlib::Deflate.deflate('Some highly compressible data' * 1024)
  [200, { 'content-encoding' => 'deflate', 'content-length' => body.bytesize.to_s }, [body]]
end

Sleep = proc do |env|
  sleep Rack::Utils.parse_query(env['QUERY_STRING']).fetch('millis').to_i / 1000.0
  [200, { 'content-type' => 'text/plain' }, ['That took a while']]
end

# `count` chunks of 1 KiB, `delay` seconds apart
SlowChunks = proc do |env|
  query = Rack::Utils.parse_query(env['QUERY_STRING'])
  delay = query.fetch('delay').to_f
  body = Enumerator.new do |y|
    query.fetch('count').to_i.times do |i|
      sleep delay if i.positive?
      y << ('x' * 1024)
    end
  end
  [200, { 'content-type' => 'text/plain' }, body]
end

# `lines` numbered lines, 100 to a chunk, so that a client can check every byte arrived once and in order
Counter = proc do |env|
  lines = Rack::Utils.parse_query(env['QUERY_STRING']).fetch('lines').to_i
  body = Enumerator.new do |y|
    0.step(lines - 1, 100) { |from| y << (from...[from + 100, lines].min).map { |i| format("%07d\n", i) }.join }
  end
  [200, { 'content-type' => 'text/plain', 'content-length' => (lines * 8).to_s }, body]
end

run Rack::URLMap.new(
  '/' => proc { [200, { 'content-length' => '7' }, ['Welcome']] },
  '/test' => Echo,
  '/timeout' => Sleep,
  '/redirect' => proc { |env| [301, { 'location' => "http://localhost:#{env['SERVER_PORT']}/test" }, []] },
  '/repetitiveheader' => proc { [200, { 'set-cookie' => %w[a=1 b=2], 'content-type' => 'text/plain' }, ['Hi.']] },
  '/deflate-compressed' => Deflate,
  '/peercert' => proc { |env| [200, { 'content-type' => 'text/plain' }, [env['puma.peercert']&.subject.to_s]] },
  '/slow-chunks' => SlowChunks,
  '/counter' => Counter,
  '/no-content' => proc { [204, {}, []] }
)
