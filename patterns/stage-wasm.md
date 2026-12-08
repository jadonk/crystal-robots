A session commits and pushes the check-in to build, then sends this run from its clone: `ocx2 create "stage CHECKIN" --pattern URL --login LOGIN --clone CODE --to POST --of CHECKIN`. LOGIN and CODE name the builder's acting login and its clone's server-code; POST is in the session's thread. URL is this file's content-addressed raw URL on crystal-robots, `https://ollama.openbeagle.org/crystal-robots/raw/HASH?m=text/plain`, HASH being this file's SHA3-256 at the check-in that holds it. It is `patterns/stage.md` with crystal-robots' WebAssembly module added, for OCX's four-file import (`import RUN --app crystal-robots`, then `accept --app crystal-robots`): `crystal-robots`, `release.txt`, `gate.txt` and `app.wasm`. The native CGI is still the entry point; nothing on the served host runs `app.wasm` in this release.

`--of` must be the check-in's full hash.

The run clones crystal-robots anonymously into its workspace and opens CHECKIN. It then makes the pinned toolchain root with `tools/wasm-root/wasm_root.cr make` at `$$workspace$$/wasm-root`: Alpine's minirootfs, checked by SHA-256, and every package in `tools/wasm-root/toolchain-x86_64.txt`, each downloaded from Alpine's mirror and checked by SHA-256, then handed to apk as files with no repositories, so nothing is installed by name. It fails naming any pinned file the mirror no longer has. The root holds Alpine's Crystal (whose LLVM has the WebAssembly target), lld, node, and the static libraries the native release links. `tools/browser-rootfs/ci_shims.cr link` puts `node`, `wasm-ld` and `crystal-wasm32` in `$$workspace$$/shims`, each running its program from that root under bwrap; the root has no browser, so the browser specs are pending.

Then `crystal run ci.cr -- build-wasm $$workspace$$/release x86_64`, niced: the whole of `crystal run ci.cr -- --with-wasm32` (shards, the API docs, the specs, the wasm32 specs among them, the format check, the example robots, the CLI smoke). The wasm32 specs include the route spec, which answers every route with `bin/crystal-robots-cgi.wasm` under node's WASI and with the native CGI, and refuses any difference, byte for byte. Only if all is green does it build the static `crystal-robots`, with the API docs embedded and linked against the root's static libraries, and check that it answers `usage: crystal-robots` with no arguments and an empty environment, as import checks it. It copies the gate's `bin/crystal-robots-cgi.wasm`, built with `--release`, into the release as `app.wasm`. It then builds the module a second time from a copy of its inputs in a fresh directory with its own compiler cache, and refuses unless that build matches the staged `app.wasm` byte for byte. It writes `gate.txt` and `release.txt` (the SHA-256 of `crystal-robots`, `gate.txt` and `app.wasm`, by name) and refuses unless the workspace's `release/` holds exactly those four regular files. The run exits with the build's status. OCX sends the four files as unversioned files under `releases/$$run$$/`; on failure they are absent.

This pattern is for x86_64 builders. The run has no homes or secrets, writes only in its workspace and ends with its parent. It needs the network (the clone, shards, Alpine's files), `bwrap` with user namespaces (the root is entered with it), and `fossil`, `crystal`, `shards` and libyaml on the builder.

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
    "file_size": "256M"
  },
  "process": {
    "user": "stage-task",
    "command": [
      "/bin/sh", "-c",
      "fossil clone $$server_url$$ $$workspace$$/clone.fossil && mkdir $$workspace$$/tree && fossil open $$workspace$$/clone.fossil $$checkin$$ --chdir $$workspace$$/tree --nosync && cd $$workspace$$/tree && crystal build tools/wasm-root/wasm_root.cr -o $$workspace$$/wasm_root && $$workspace$$/wasm_root make $$workspace$$/wasm-root && crystal build tools/browser-rootfs/ci_shims.cr -o $$workspace$$/ci_shims && $$workspace$$/ci_shims link $$workspace$$/shims && nice -n 19 ionice -c3 crystal run ci.cr -- build-wasm $$workspace$$/release x86_64"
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
      "PATH": "$$workspace$$/shims:/usr/local/bin:/usr/bin:/bin",
      "CI_SHIMS_ROOTFS": "$$workspace$$/wasm-root",
      "CRYSTAL_WASM32": "crystal-wasm32"
    }
  }
}
```
