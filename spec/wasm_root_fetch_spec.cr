require "spec"
require "socket"
require "compress/gzip"
require "../tools/wasm-root/fetch"

# A local server answering each request with a canned reply chosen by its
# path, written raw so a reply can lie about its length or close early.
private REPLIES = {
  "/whole"    => "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello",
  "/cut"      => "HTTP/1.1 200 OK\r\nContent-Length: 1000\r\nConnection: close\r\n\r\n123456789",
  "/missing"  => "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
  "/broken"   => "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 8\r\nConnection: close\r\n\r\nHTTP 404",
  "/unsized"  => "HTTP/1.0 200 OK\r\nConnection: close\r\n\r\nno length here",
  "/moved"    => "HTTP/1.1 302 Found\r\nLocation: /missing\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
  "/partial"  => "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-4/1000\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello",
  "/stale"    => "HTTP/1.1 304 Not Modified\r\nLocation: /missing\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
  "/gzip"     => "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello",
  "/encoded"  => "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello",
  "/framed"   => "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\nConnection: close\r\n\r\n5\r\nhello\r\n0\r\n\r\n",
  "/moved-ok" => "HTTP/1.1 302 Found\r\nLocation: /whole\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
}

# How many connections the server has taken, for the hang-up case.
private ACCEPTED = [0]

private def with_server(address = "127.0.0.1", &)
  server = TCPServer.new(address, 0)
  spawn do
    while client = server.accept?
      ACCEPTED[0] += 1
      begin
        path = client.gets.to_s.split(' ')[1]? || "/"
        gzip_asked = false
        while (line = client.gets) && !line.chomp.empty?
          gzip_asked = true if line.downcase.starts_with?("accept-encoding:") && line.downcase.includes?("gzip")
        end
        # /hangup closes without a word on its first connection, and would
        # answer whole on a second, as a flaky mirror might.
        next if path == "/hangup" && ACCEPTED[0] == 1
        path = "/whole" if path == "/hangup"
        # /gzip answers like a real server: gzipped, with the compressed
        # length, when the client asks for gzip; else the plain bytes.
        if path == "/gzip" && gzip_asked
          packed = IO::Memory.new
          Compress::Gzip::Writer.open(packed, &.print("hello"))
          client << "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: #{packed.size}\r\nConnection: close\r\n\r\n"
          client.write(packed.to_slice)
        else
          client << (REPLIES[path]? || REPLIES["/missing"])
        end
        client.flush
      ensure
        client.close
      end
    end
  end
  begin
    yield "http://#{address.includes?(':') ? "[#{address}]" : address}:#{server.local_address.port}"
  ensure
    server.close
  end
end

describe WasmRoot::Fetch do
  it "refuses a redirect from https to plain http, and follows the others" do
    expect_raises(WasmRoot::Fetch::Error, "https://a.example/f redirects to http://b.example/f, leaving https") do
      WasmRoot::Fetch.redirect("https://a.example/f", "http://b.example/f")
    end
    WasmRoot::Fetch.redirect("https://a.example/f", "https://b.example/g").should eq("https://b.example/g")
    WasmRoot::Fetch.redirect("https://a.example/d/f", "g").should eq("https://a.example/d/g")
    WasmRoot::Fetch.redirect("http://a.example/f", "https://b.example/f").should eq("https://b.example/f")
    WasmRoot::Fetch.redirect("http://a.example/f", "http://b.example/f").should eq("http://b.example/f")
  end
  it "gives up on a mirror that goes silent, saying so, instead of hanging" do
    # Takes the request, says nothing, and hangs up by itself after 3 s, so
    # a downloader with no time limit fails this test (with a different
    # error) rather than hanging it.
    server = TCPServer.new("127.0.0.1", 0)
    received = Channel(Bool).new(1)
    done = Channel(Nil).new(1)
    spawn do
      begin
        if client = server.accept?
          begin
            received.send(!(client.gets rescue nil).to_s.empty?)
            sleep 3.seconds
          ensure
            client.close
          end
        end
      ensure
        done.send(nil)
      end
    end
    begin
      started = Time.monotonic
      expect_raises(IO::TimeoutError) do
        WasmRoot::Fetch.get("http://127.0.0.1:#{server.local_address.port}/whole", silence: 300.milliseconds)
      end
      waited = Time.monotonic - started
      # the request arrived (it timed out waiting for the reply, not to
      # connect); a wait of its own, so this can't hang either
      arrived = select
      when got = received.receive then got
      when timeout(1.second) then false
      end
      arrived.should be_true
      waited.should be >= 250.milliseconds
      waited.should be < 3.seconds
    ensure
      server.close
      done.receive
    end
  end
  it "reaches an IPv6 address written in brackets" do
    server = TCPServer.new("::1", 0) rescue nil
    if server
      server.close
      with_server("::1") { |base| WasmRoot::Fetch.get("#{base}/whole").not_nil!.to_a.should eq("hello".to_slice.to_a) }
    else
      pending! "no IPv6 loopback here"
    end
  end

  it "checks a certificate against a name without its final dot" do
    WasmRoot::Fetch.tls_name("dl-cdn.alpinelinux.org.").should eq("dl-cdn.alpinelinux.org")
    WasmRoot::Fetch.tls_name("dl-cdn.alpinelinux.org").should eq("dl-cdn.alpinelinux.org")
  end

  it "closes its connection when the encrypted connection can't start" do
    # A server that takes the connection and hangs up at once, so the
    # handshake fails; its side is closed before the client sees the end.
    server = TCPServer.new("127.0.0.1", 0)
    spawn { (client = server.accept?) && client.close }
    begin
      before = Dir.children("/proc/self/fd").size
      expect_raises(Exception) { WasmRoot::Fetch.get("https://127.0.0.1:#{server.local_address.port}/whole") }
      Dir.children("/proc/self/fd").size.should eq before
    ensure
      server.close
    end
  end
  it "sends a request once: a connection closed before any reply is an error, not a quiet second try" do
    ACCEPTED[0] = 0
    with_server do |base|
      expect_raises(WasmRoot::Fetch::Error, "the connection closed before any reply") { WasmRoot::Fetch.get("#{base}/hangup") }
    end
    ACCEPTED[0].should eq 1
  end
  it "returns a whole file" do
    with_server { |base| WasmRoot::Fetch.get("#{base}/whole").not_nil!.to_a.should eq("hello".to_slice.to_a) }
  end

  it "refuses a body shorter than its Content-Length, so a cut-off download can't become a pin" do
    with_server do |base|
      error = expect_raises(WasmRoot::Fetch::Error) { WasmRoot::Fetch.get("#{base}/cut") }
      error.message.should eq("got 9 of 1000 bytes")
    end
  end

  it "takes a 404 as absent, by its status, even after a redirect" do
    with_server do |base|
      WasmRoot::Fetch.get("#{base}/missing").should be_nil
      WasmRoot::Fetch.get("#{base}/moved").should be_nil
      WasmRoot::Fetch.get("#{base}/moved-ok").not_nil!.size.should eq(5)
    end
  end

  it "refuses any other status, whatever its body says" do
    with_server do |base|
      error = expect_raises(WasmRoot::Fetch::Error) { WasmRoot::Fetch.get("#{base}/broken") }
      error.message.should eq("HTTP 500")
    end
  end

  it "refuses a 206, a part of the file whose Content-Length matches the part" do
    with_server do |base|
      error = expect_raises(WasmRoot::Fetch::Error) { WasmRoot::Fetch.get("#{base}/partial") }
      error.message.should eq("HTTP 206")
    end
  end

  it "follows only real redirects: a 304 with a Location is an error, not a hop to a 404" do
    with_server do |base|
      error = expect_raises(WasmRoot::Fetch::Error) { WasmRoot::Fetch.get("#{base}/stale") }
      error.message.should eq("HTTP 304")
    end
  end

  it "doesn't ask for gzip, so the length check runs on the bytes as sent" do
    with_server { |base| WasmRoot::Fetch.get("#{base}/gzip").not_nil!.to_a.should eq("hello".to_slice.to_a) }
  end

  it "refuses an encoded reply even unasked, since pin would hash the encoded bytes" do
    with_server do |base|
      error = expect_raises(WasmRoot::Fetch::Error) { WasmRoot::Fetch.get("#{base}/encoded") }
      error.message.not_nil!.should start_with("Content-Encoding gzip")
    end
  end

  it "refuses a reply framed by both Transfer-Encoding and Content-Length" do
    with_server do |base|
      error = expect_raises(WasmRoot::Fetch::Error) { WasmRoot::Fetch.get("#{base}/framed") }
      error.message.should eq("both Transfer-Encoding and Content-Length")
    end
  end

  it "refuses a reply without Content-Length" do
    with_server do |base|
      error = expect_raises(WasmRoot::Fetch::Error) { WasmRoot::Fetch.get("#{base}/unsized") }
      error.message.not_nil!.should start_with("no Content-Length")
    end
  end
end
