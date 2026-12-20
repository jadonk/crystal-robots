# The download `wasm_root pin` trusts: a pin is the SHA-256 of what this
# returns, so it must be the whole file or nothing (How we build §4, §5).
# A file of its own so spec/wasm_root_fetch_spec.cr can load it.
# (tools/browser-rootfs/rootfs.cr's BrowserRootfs.fetch is kept as copied
# from ocx-console; `wasm_root make` still uses it, safely, since make
# checks every file against its pin.)
require "http/client"

module WasmRoot
  module Fetch
    class Error < Exception
    end

    # The redirects followed. Other 3xx answers (a 304, say) are errors, even
    # with a Location header.
    FOLLOWED = {301, 302, 303, 307, 308}

    # `url`'s bytes, following up to `redirects` redirects; nil when the
    # server answers 404 (the file isn't there). Raises Error for any other
    # status, for a response with no Content-Length (a cut-off download
    # couldn't be told from a whole one), and for a body shorter than its
    # Content-Length. A longer body can't be seen: HTTP::Client hands over
    # only Content-Length bytes (DEBT.md). Network errors raise as Crystal
    # raises them.
    def self.get(url : String, redirects : Int32 = 5) : Bytes?
      uri = URI.parse(url)
      client = HTTP::Client.new(uri)
      # No Accept-Encoding: gzip. Crystal would decompress such a reply and drop
      # its Content-Length, so the length check couldn't run; the bytes are
      # taken as sent.
      client.compress = false
      client.get(uri.request_target) do |response|
        if FOLLOWED.includes?(response.status_code) && redirects > 0 && (to = response.headers["Location"]?)
          return get(URI.parse(url).resolve(to).to_s, redirects - 1)
        end
        return nil if response.status == HTTP::Status::NOT_FOUND
        # Exactly 200: a 206 is a part of the file, with a Content-Length to match.
        raise Error.new("HTTP #{response.status_code}") unless response.status == HTTP::Status::OK
        # The bytes pinned must be the file's own: a Content-Encoding would
        # make pin hash the encoded bytes (make's download decodes them), and
        # Transfer-Encoding beside Content-Length is malformed framing.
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
    ensure
      client.try(&.close)
    end
  end
end
