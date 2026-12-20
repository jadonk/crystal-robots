# The one place the WebAssembly build asks its host to read the repository:
# the `query` call of the `console_host` import module, which Stone and
# wasm-runtime answer today (ollama docs/wasm-host.md, "Existing hosts").
# Request {"sql": TEXT, "args": [TEXT...]} (no "repository": the app's own);
# reply {"rows": [[VALUE...]]} or {"error": TEXT}. When the agreed
# ocx_host_v1 gains approved named queries, this file is what changes
# (DEBT.md).
require "json"

module CrystalRobots::Web::HostQuery
  {% if flag?(:wasm32) %}
    @[Link(wasm_import_module: "console_host")]
    lib LibConsoleHost
      fun query(request : UInt8*, size : Int32) : Int32
      fun reply(buffer : UInt8*, size : Int32) : Int32
    end
  {% end %}

  # The host's reply to `sql` with `args`, as JSON text, or nil when the
  # host gave none (-1). Only the wasm32 build has a host to ask.
  def self.call(sql : String, args : Array(String)) : String?
    {% if flag?(:wasm32) %}
      request = {"sql" => sql, "args" => args}.to_json
      size = LibConsoleHost.query(request.to_unsafe, request.bytesize)
      return nil if size < 0
      buffer = Bytes.new(size)
      LibConsoleHost.reply(buffer.to_unsafe, size)
      String.new(buffer)
    {% else %}
      raise "HostQuery.call: only the wasm32 build has a host"
    {% end %}
  end
end
