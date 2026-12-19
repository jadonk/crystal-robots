A session commits and pushes the check-in to check, then sends this run from its clone: `ocx2 create "gate CHECKIN" --pattern URL --login LOGIN --clone CODE --to POST --of CHECKIN`. LOGIN and CODE name the builder's acting login and its clone's server-code; POST is in the session's thread. URL is this file's content-addressed raw URL on crystal-robots, `https://ollama.openbeagle.org/crystal-robots/raw/HASH?m=text/plain`, HASH being this file's SHA3-256 at the check-in that holds it. It runs crystal-robots' whole gate and publishes nothing: the run's exit status and the last of its output are the result. It is for aarch64-1, where gates run rather than on x86-1, which is also the server's host; it works the same on an x86_64 builder. Releases still come from `patterns/stage-wasm.md` on x86_64.

`--of` must be the check-in's full hash.

The run clones crystal-robots anonymously into its workspace and opens CHECKIN. It then makes the pinned reader root with `tools/wasm-root/wasm_root.cr make --reader` at `$$workspace$$/wasm-root`, for the builder's own architecture: the toolchain root plus curl, Chromium and a font, so the gate runs the browser specs too. (Releases build in the smaller toolchain root, `patterns/stage-wasm.md`, which needs no browser.) Alpine's minirootfs for that architecture is checked as a whole against a pinned SHA-256 before it is extracted; its own packages are covered by that digest, not one by one. Every package added to it is listed in `tools/wasm-root/toolchain-reader-aarch64.txt` (or `toolchain-reader-x86_64.txt`), downloaded from Alpine's mirror, checked by its own SHA-256, and handed to apk as a file with no repositories, so nothing is installed by name; make then checks that every package it promises is installed. It fails naming any pinned file the mirror no longer has. Each architecture has its own list, resolved by apk from Alpine's current files, so a few dependencies differ between them in name or version; both hold Alpine's Crystal 1.18.2 (whose LLVM has the WebAssembly target), shards, lld, node, git, the headers of libyaml and OpenSSL, the static libraries, curl, Chromium and a font. `tools/browser-rootfs/ci_shims.cr link` puts `crystal`, `crystal-wasm32`, `node`, `wasm-ld` and `chromium-browser` in `$$workspace$$/shims`, each running its program from that root under bwrap (`--root` names the root; link writes it beside the copies, since settings are options, never environment variables); with them first on PATH, `crystal run ci.cr` runs ci.cr inside the root, and so does everything it starts. The builder's own Crystal only compiles those two helpers. From then on every Crystal step is the root's 1.18.2: ci.cr checks the compiler it runs before anything else, and the WebAssembly compiler before building either module (`CRYSTAL_VERSION` in ci.cr says why).

Then `crystal run ci.cr -- --with-wasm32`, niced: shards, the API docs, the build, both WebAssembly modules (the browser compiler and the CGI), the specs, the format check, the example robots and the CLI smoke. Among the specs: compiled robots run under node and checked against the interpreter, result for result and cycle for cycle; the browser compiler run under node through the page's own WASI shim; and the route spec, which answers its listed requests and a ladder of generated tournament requests, with saved robots off, both with the CGI module and with the native CGI handler, refusing any difference, byte for byte, and any request over 128 MiB or 60 s. The four browser specs that the toolchain root left pending run here too, since the reader root has Chromium. The run exits with the gate's status; when it passes, its output ends with `== ci.cr: all green (with wasm32)`.

The run has no homes or secrets, writes only in its workspace and ends with its parent. Its files are limited to 320M (limits.file_size): the reader root's Chromium binary is 255.3 MiB on x86_64, so the earlier 256M left it 0.7 MiB from failing; `wasm_root make` names any file within 8 MiB of the limit. Its temporary files go to the sandbox's own `/tmp`. It needs the network (the clone, shards, Alpine's files, and the WASI sysroot ci.cr downloads from GitHub and checks by SHA-256), `bwrap` with user namespaces (the root is entered with it), and, on the builder, `fossil` (the clone), `crystal` (only to build `wasm_root` and `ci_shims`, which then run the root's), `tar` and `ionice`.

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
      "fossil clone $$server_url$$ $$workspace$$/clone.fossil && mkdir $$workspace$$/tree && fossil open $$workspace$$/clone.fossil $$checkin$$ --chdir $$workspace$$/tree --nosync && cd $$workspace$$/tree && crystal build tools/wasm-root/wasm_root.cr -o $$workspace$$/wasm_root && $$workspace$$/wasm_root make $$workspace$$/wasm-root --reader && crystal build tools/browser-rootfs/ci_shims.cr -o $$workspace$$/ci_shims && $$workspace$$/ci_shims link $$workspace$$/shims --root $$workspace$$/wasm-root && nice -n 19 ionice -c3 crystal run ci.cr -- --with-wasm32"
    ],
    "cwd": "$$workspace$$",
    "keep": {"stderr": "4K", "stdout": "4K", "stdout_when": "always"},
    "unversioned_files": [],
    "env": {
      "HOME": "$$workspace$$",
      "USER": "$$process_user$$",
      "PATH": "$$workspace$$/shims:/usr/local/bin:/usr/bin:/bin"
    }
  }
}
```
