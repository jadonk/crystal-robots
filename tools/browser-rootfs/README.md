# A browser for this session

Copied from ocx-console (MIT, https://ollama.openbeagle.org/ocx-console), check-in 170ebb1105. Here it makes the Alpine static libraries that `crystal run ci.cr -- build OUT x86_64` links (`./browser_rootfs make-static`, about 17 MiB, at `$HOME/browser-rootfs`), as `patterns/stage.md` does in a stage run. `make` adds Chromium for headless page checks.

The session's host has no browser, and no root. `browser_rootfs.cr` makes an
Alpine root file system holding Chromium, and runs commands inside it, with
`bwrap` in a user namespace. Its seed is bootstrap-qcow2's: Alpine 3.23.2's
minirootfs, checked against Alpine's `.sha256`, `etc/resolv.conf` written
from outside, then `apk add` from inside.

Needs: Crystal (1.19.1 here), `bwrap`, `tar`, unprivileged user namespaces,
and about 760 MiB for the root file system. It is made at `$HOME/browser-rootfs`,
outside the checkout, unless a path is given.

Make it (about a minute; run again, it changes nothing but adds what's missing):

    crystal build tools/browser-rootfs/browser_rootfs.cr -o browser_rootfs
    ./browser_rootfs make

It ends by printing Chromium's version: `Chromium 149.0.7827.53 Alpine Linux`
on 2026-11-04.

Open a page and print what its script drew:

    ./browser_rootfs run -- chromium-browser --headless --no-sandbox \
      --disable-gpu --disable-dev-shm-usage --virtual-time-budget=5000 \
      --dump-dom URL

`--no-sandbox` because Chromium's own sandbox can't nest in this one. It
shares the host's network, so `localhost` is the host's. D-Bus errors on
standard error are expected and harmless.

## The wasm32 gate and the blog check, without a host install

`ci_shims.cr` (crystal-robots' own) runs what `crystal run ci.cr -- --with-wasm32`
and `spec/blog_diffs_spec.cr` need from inside this root file system: `node`,
`wasm-ld`, `chromium-browser`, and `crystal-wasm32`, Alpine's Crystal, whose
LLVM has the WebAssembly target that this host's Crystal lacks.

    crystal build tools/browser-rootfs/ci_shims.cr -o ci_shims
    ./ci_shims make $HOME/browser-rootfs   # make, then apk add nodejs lld crystal
    ./ci_shims link $HOME/ci-bin --root $HOME/browser-rootfs
    PATH=$HOME/ci-bin:$PATH crystal run ci.cr -- --with-wasm32 --crystal-wasm32 crystal-wasm32

It ends with `== ci.cr: all green (with wasm32)`, and the blog's headless check
runs. The specs that check compiled robots once ran under wasmer and stayed
pending without it; they run under node now, and fail if node is missing (see
the header of `ci.cr`).
