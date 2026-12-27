# frozen_string_literal: true

require 'socket'

# A CONNECT-only HTTP proxy that tunnels to wherever it is asked to. Yields its address and the
# heads of the CONNECT requests it got, as they arrived
module ConnectProxy
  def with_connect_proxy
    server = TCPServer.new('127.0.0.1', 0)
    heads = Queue.new
    acceptor = Thread.new do
      loop { Thread.new(server.accept) { |client| tunnel(client, heads) } }
    rescue IOError, SystemCallError
      nil # closed, we are done
    end
    yield "127.0.0.1:#{server.addr[1]}", heads
  ensure
    server&.close
    acceptor&.join(2)
  end

  private

  def tunnel(client, heads)
    head = +''
    while (line = client.gets) && line != "\r\n"
      head << line
    end
    heads << head
    upstream = TCPSocket.new(*head[/\ACONNECT (\S+)/, 1].split(':'))
    client.write("HTTP/1.1 200 Connection established\r\n\r\n")
    [Thread.new { relay(client, upstream) }, Thread.new { relay(upstream, client) }].each(&:join)
  rescue IOError, SystemCallError
    nil
  ensure
    [client, upstream].each { |io| io&.close unless io&.closed? }
  end

  def relay(from, to)
    IO.copy_stream(from, to)
  rescue IOError, SystemCallError
    nil
  ensure
    to.close_write unless to.closed?
  end
end

RSpec.configure { |c| c.include ConnectProxy }
