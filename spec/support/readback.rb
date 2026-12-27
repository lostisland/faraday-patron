# frozen_string_literal: true

require 'json'

# What the test server's /test saw of a request (see config.ru)
module Readback
  Request = Data.define(:fullpath, :request_method, :header, :body, :client_port)

  def readback(json)
    attrs = JSON.parse(json)
    Request.new(fullpath: attrs['fullpath'], request_method: attrs['request_method'], header: attrs['header'],
                body: attrs['body_base64'].unpack1('m0'), client_port: attrs['client_port'])
  end
end

RSpec.configure { |c| c.include Readback }
