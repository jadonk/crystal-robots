# The download `wasm_root pin` trusts: a pin is the SHA-256 of what this
# returns, so it must be the whole file or nothing (How we build §4, §5).
# A file of its own so spec/wasm_root_fetch_spec.cr can load it.
# `wasm_root make` downloads through it too (wasm_root.cr's download).
require "http/client"
require "openssl"
require "socket"

module WasmRoot
  module Fetch
    class Error < Exception
    end

    # The redirects followed. Other 3xx answers (a 304, say) are errors, even
    # with a Location header.
    FOLLOWED = {301, 302, 303, 307, 308}

    # How long a mirror may stay silent: to connect, and between bytes while
    # sending or receiving. Past it the download fails with IO::TimeoutError,
    # naming the wait, rather than hanging (How we build §5). A slow mirror
    # that keeps sending isn't silent and isn't cut off.
    SILENCE = 60.seconds

    # `url`'s bytes, following up to `redirects` redirects; nil when the
    # server answers 404 (the file isn't there). Raises Error for any other
    # status, for a response with no Content-Length (a cut-off download
    # couldn't be told from a whole one), and for a body shorter than its
    # Content-Length. A longer body can't be seen here: the reply parser
    # hands over only Content-Length bytes, so `wasm_root pin` checks each
    # file's size against APKINDEX. A connection closed before any
    # reply raises Error: the request is sent once, never again behind our
    # back. Network errors raise as Crystal raises them.
    def self.get(url : String, redirects : Int32 = 5, silence : Time::Span = SILENCE) : Bytes?
      uri = URI.parse(url)
      once(uri, silence) do |response|
        if FOLLOWED.includes?(response.status_code) && redirects > 0 && (to = response.headers["Location"]?)
          return get(redirect(url, to), redirects - 1, silence)
        end
        return nil if response.status == HTTP::Status::NOT_FOUND
        # Exactly 200: a 206 is a part of the file, with a Content-Length to match.
        raise Error.new("HTTP #{response.status_code}") unless response.status == HTTP::Status::OK
        # The bytes must be the file's own: a Content-Encoding would make pin
        # hash, and make install, encoded bytes, so pin and make both refuse
        # one; and Transfer-Encoding beside Content-Length is malformed framing.
        if (encoding = response.headers["Content-Encoding"]?) && encoding.downcase != "identity"
          raise Error.new("Content-Encoding #{encoding}: the bytes sent aren't the file's own")
        end
        if response.headers["Transfer-Encoding"]? && response.headers["Content-Length"]?
          raise Error.new("both Transfer-Encoding and Content-Length")
        end
        length = response.headers["Content-Length"]?.try(&.to_i64?)
        raise Error.new("no Content-Length, so a cut-off download can't be told from a whole one") unless length
        io = IO::Memory.new
        IO.copy(response.body_io, io)
        raise Error.new("got #{io.size} of #{length} bytes") unless io.size == length
        io.to_slice
      end
    end

    # Where a redirect from `url` to `location` leads. A download that began
    # over https stays on https: a redirect to plain http is refused, since
    # it would send the rest in the clear (§5).
    def self.redirect(url : String, location : String) : String
      from = URI.parse(url)
      to = from.resolve(location)
      if from.scheme == "https" && to.scheme != "https"
        raise Error.new("#{url} redirects to #{to}, leaving https")
      end
      to.to_s
    end

    # One GET of `uri` on a connection of its own, its reply yielded. Not
    # HTTP::Client: when a connection closes before any reply, it sends the
    # request again on a new one and says nothing, so a mirror's first
    # failure couldn't be seen. The reply is read with HTTP::Client's own
    # parser, without decompressing: no Accept-Encoding is sent, and the
    # bytes are taken as sent, so the length check can run.
    # The name a certificate is checked against: a fully qualified name's
    # final dot dropped, as HTTP::Client does, since certificates don't carry it.
    def self.tls_name(name : String) : String
      name.rchop('.')
    end

    def self.once(uri : URI, silence : Time::Span = SILENCE, &)
      # hostname: an IPv6 address without its brackets, for the socket and
      # the certificate; the Host header keeps them.
      name = uri.hostname || raise Error.new("#{uri} names no host")
      tls = case uri.scheme
            when "https" then true
            when "http"  then false
            else              raise Error.new("#{uri}: only http and https are fetched")
            end
      port = uri.port || (tls ? 443 : 80)
      socket = TCPSocket.new(name, port, connect_timeout: silence)
      socket.read_timeout = silence
      socket.write_timeout = silence
      io = begin
        tls ? OpenSSL::SSL::Socket::Client.new(socket, OpenSSL::SSL::Context::Client.new, sync_close: true, hostname: tls_name(name)) : socket
      rescue ex
        socket.close # a failed handshake (a bad certificate, say) leaves it open
        raise ex
      end
      begin
        request = HTTP::Request.new("GET", uri.request_target)
        request.headers["Host"] = uri.port ? "#{uri.host}:#{port}" : uri.host.to_s
        request.headers["User-Agent"] = "crystal-robots wasm_root"
        request.headers["Connection"] = "close"
        request.to_io(io)
        io.flush
        HTTP::Client::Response.from_io?(io, decompress: false) do |response|
          raise Error.new("the connection closed before any reply") unless response
          yield response
        end
      ensure
        io.close
      end
    end
  end
end
