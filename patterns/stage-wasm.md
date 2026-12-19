A session commits and pushes the check-in to build, then sends this run from its clone: `ocx2 create "stage CHECKIN" --pattern URL --login LOGIN --clone CODE --to POST --of CHECKIN`. LOGIN and CODE name the builder's acting login and its clone's server-code; POST is in the session's thread. URL is this file's content-addressed raw URL on crystal-robots, `https://ollama.openbeagle.org/crystal-robots/raw/HASH?m=text/plain`, HASH being this file's SHA3-256 at the check-in that holds it. It is `patterns/stage.md` with crystal-robots' WebAssembly module added, for OCX's four-file import (`import RUN --app crystal-robots`, then `accept --app crystal-robots`): `crystal-robots`, `release.txt`, `gate.txt` and `app.wasm`. The native CGI is still the entry point; nothing on the served host runs `app.wasm` in this release. OCX compares a stage run with the app's registered stage pattern, so the app's registration must name this pattern, not `patterns/stage.md`, before such a run is imported.

`--of` must be the check-in's full hash.

The run clones crystal-robots anonymously into its workspace and opens CHECKIN. It then makes the pinned toolchain root with `tools/wasm-root/wasm_root.cr make` at `$$workspace$$/wasm-root`. Alpine's minirootfs is checked as a whole against a pinned SHA-256 before it is extracted; its own packages are covered by that digest, not one by one. Every package added to it is listed in `tools/wasm-root/toolchain-x86_64.txt`, downloaded from Alpine's mirror, checked by its own SHA-256, and handed to apk as a file with no repositories, so nothing is installed by name; make then checks that every package it promises is installed. It fails naming any pinned file the mirror no longer has. The root holds Alpine's Crystal 1.18.2 (whose LLVM has the WebAssembly target), shards, lld, node, git, the headers of libyaml and OpenSSL, and the static libraries the native release links. `tools/browser-rootfs/ci_shims.cr link` puts `crystal`, `crystal-wasm32`, `node` and `wasm-ld` in `$$workspace$$/shims`, each running its program from that root under bwrap (`--root` names the root; link writes it beside the copies, since settings are options, never environment variables); with them first on PATH, `crystal run ci.cr` runs ci.cr inside the root, and so does everything it starts. Every Crystal step is that one 1.18.2, which ci.cr checks before anything else (`CRYSTAL_VERSION` in ci.cr says why it isn't the builder's own Crystal). The four browser specs are always pending here: the shim runs ci.cr inside the root, which has no browser, with the root's own PATH. The Pages workflow runs them.

Then `crystal run ci.cr -- build-wasm $$workspace$$/release x86_64 --root $$workspace$$/wasm-root` (`--root` names the root whose static libraries the release links), niced: the whole of `crystal run ci.cr -- --with-wasm32` (shards, the API docs, the specs, the wasm32 specs among them, the format check, the example robots, the CLI smoke). The wasm32 specs include the route spec, which answers each of its listed requests, with saved robots off, both with `bin/crystal-robots-cgi.wasm` under node's WASI and with the native CGI handler, and refuses any difference, byte for byte. Only if all is green does it build the static `crystal-robots`, with the API docs embedded and linked against the root's static libraries, and check that it answers `usage: crystal-robots` with no arguments and an empty environment, as import checks it. It copies the gate's `bin/crystal-robots-cgi.wasm`, built with `--release`, into the release as `app.wasm`. It then builds the module a second time from a copy of the project files it reads, in a fresh directory with its own compiler cache and the same WASI sysroot, and refuses unless that build matches the staged `app.wasm` byte for byte. It writes `gate.txt` and `release.txt` (the SHA-256 of `crystal-robots`, `gate.txt` and `app.wasm`, by name) and refuses unless the folder it assembles holds exactly those four regular files; only then is that folder renamed to the workspace's `release/`. The run exits with the build's status. OCX sends the four files as unversioned files under `releases/$$run$$/`; on failure `release/` doesn't exist, so there are none to send.

This pattern is for x86_64 builders. The run has no homes or secrets, writes only in its workspace and ends with its parent. Its files are limited to 320M (limits.file_size), the same as gate.md, whose reader root holds Chromium at 255.3 MiB on x86_64; this pattern's toolchain root has no browser, and `wasm_root make` checks the same 320M. Its temporary files go to the sandbox's own `/tmp`. It needs the network (the clone, shards, Alpine's files, and the WASI sysroot ci.cr downloads from GitHub and checks by SHA-256), `bwrap` with user namespaces (the root is entered with it), and, on the builder, `fossil` (the clone), `crystal` (only to build `wasm_root` and `ci_shims`, which then run the root's), `tar` and `ionice`.

```json
{
  "workspace": [
    {
      "step": "directory",
      "at": "$$root$$/$$process_user$$/projects/$$repository_name$$/$$run$$",
      "remove_on": "saved"
    }
  ],
  "sandbox": {
    "uid": 1000,
    "gid": 1000,
    "linux_capabilities": [],
    "network": true,
    "isolate_terminal": true,
    "ends_with_parent": true,
    "read_only": [
      "/usr", "/bin", "/sbin", "/lib", "/lib64",
      "/etc/resolv.conf", "/etc/hosts", "/etc/nsswitch.conf", "/etc/ssl/certs"
    ],
    "read_write": ["$$workspace$$"],
    "homes": [],
    "created_files": [
      {
        "at": "/etc/passwd",
        "text": "$$process_user$$:x:1000:1000::$$workspace$$:/bin/sh\n"
      }
    ],
    "proc": "/proc",
    "dev": "/dev",
    "tmp": "/tmp"
  },
  "limits": {
    "wall": "2h",
    "cpu": 3600,
    "processes": 512,
    "file_size": "320M"
  },
  "process": {
    "user": "stage-task",
    "command": [
      "/bin/sh", "-c",
      "fossil clone $$server_url$$ $$workspace$$/clone.fossil && mkdir $$workspace$$/tree && fossil open $$workspace$$/clone.fossil $$checkin$$ --chdir $$workspace$$/tree --nosync && cd $$workspace$$/tree && crystal build tools/wasm-root/wasm_root.cr -o $$workspace$$/wasm_root && $$workspace$$/wasm_root make $$workspace$$/wasm-root && crystal build tools/browser-rootfs/ci_shims.cr -o $$workspace$$/ci_shims && $$workspace$$/ci_shims link $$workspace$$/shims --root $$workspace$$/wasm-root && nice -n 19 ionice -c3 crystal run ci.cr -- build-wasm $$workspace$$/release x86_64 --root $$workspace$$/wasm-root"
    ],
    "cwd": "$$workspace$$",
    "keep": {"stderr": "4K", "stdout": "4K", "stdout_when": "always"},
    "unversioned_files": [
      {"at": "$$workspace$$/release/crystal-robots", "as": "releases/$$run$$/crystal-robots"},
      {"at": "$$workspace$$/release/release.txt", "as": "releases/$$run$$/release.txt"},
      {"at": "$$workspace$$/release/gate.txt", "as": "releases/$$run$$/gate.txt"},
      {"at": "$$workspace$$/release/app.wasm", "as": "releases/$$run$$/app.wasm"}
    ],
    "env": {
      "HOME": "$$workspace$$",
      "USER": "$$process_user$$",
      "PATH": "$$workspace$$/shims:/usr/local/bin:/usr/bin:/bin"
    }
  }
}
```
