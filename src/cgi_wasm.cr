# The Fossil CGI (src/web/cgi.cr) alone, for `--target wasm32-unknown-wasi`:
# a WASI command that serves one request from its CGI variables, stdin and
# stdout, the way the WASM host API runs an app. `crystal run ci.cr --
# --with-wasm32` builds it as bin/crystal-robots-cgi.wasm for
# spec/wasm32_cgi_spec.cr; nothing deploys it yet.
require "./crystal-robots"
require "./web/cgi"

CrystalRobots::Web::CGI.new.serve
