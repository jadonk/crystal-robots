A session commits and pushes the check-in to check, then sends this run from its clone: `ocx2 create "try-it CHECKIN" --pattern URL --login LOGIN --clone CODE --to POST --of CHECKIN`. LOGIN and CODE name the builder's acting login and its clone's server-code; POST is in the session's thread. URL is this file's content-addressed raw URL on crystal-robots, `https://ollama.openbeagle.org/crystal-robots/raw/HASH?m=text/plain`, HASH being this file's SHA3-256 at the check-in that holds it. It checks the blog's "Try it" blocks at CHECKIN and publishes nothing: the run's exit status and the last of its output are the result. It is for aarch64-1, like `patterns/gate.md`; it works the same on an x86_64 builder.

`--of` must be the check-in's full hash.

The run clones crystal-robots anonymously into its workspace and opens CHECKIN. As in `patterns/gate.md`, it makes the pinned toolchain root with `tools/wasm-root/wasm_root.cr make` at `$$workspace$$/wasm-root`: Alpine's minirootfs is checked as a whole against its pinned SHA-256, and each package added to it against its own. PATH names `$$workspace$$/shims` first from the start, but that folder doesn't exist until `ci_shims link` makes it, last, so the builder's own Crystal compiles all three helpers: `wasm_root`, `tools/try_it/try_it.cr` and `ci_shims`.

It then runs two checks, both at `nice -n 19` and `ionice -c3` (so try_it's own host git clone is niced too):
1. `crystal spec spec/try_it_blocks_spec.cr`, inside the root through the shim. It parses every block in `site/blog/index.html` and checks each names a commit, has commands, and marks its varying parts well; ci.cr runs the same spec in the full gate.
2. `try_it --only c-u-1 --root $$workspace$$/wasm-root --work $$workspace$$/try-it-work`: one cheap block run end to end. try_it takes its settings as options, never from the environment. `try_it` clones the project from GitHub at the block's commit into `$$workspace$$/try-it-work`, runs the block's commands with `/bin/sh` inside the same pinned root (bwrap, read-only), and compares what they print with the page by the matching rules in `tools/try_it/blocks.cr`: output is normalized (terminal colour codes and GC warnings dropped, trailing spaces trimmed), lines before the first shown line are ignored (git's checkout chatter), `...` marks a cut, and only parts the page marks as varying may differ. It then removes the clone.

The run exits non-zero if either fails: try_it exits 1 when a block's output differs and 2 when a block can't run for want of something the root lacks. A passing run's output ends with `PASS c-u-1 (aed79db) in SECONDS s` and `1 passed, 0 failed, 0 can't run here, of 1 blocks`.

The run has no homes or secrets, writes only in its workspace and ends with its parent. Its files are limited to 320M (limits.file_size), the same as gate.md, whose reader root holds Chromium at 255.3 MiB on x86_64; this pattern's toolchain root has no browser, and `wasm_root make` checks the same 320M. It needs the network (the clone, Alpine's files, and GitHub for the block's clone), `bwrap` with user namespaces, and, on the builder, `fossil`, `crystal` (only to build the three helpers), `git` and `setsid` (try_it clones on the host, in its own process group so a timeout can stop it), `/bin/sh`, `mkdir`, `nice`, `ionice` and a gzip-capable `tar`; working pseudo-terminals (`/dev/ptmx`, `/dev/pts`: try_it runs each block on one, as a reader's terminal); and user and PID namespaces for bwrap.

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
      "fossil clone $$server_url$$ $$workspace$$/clone.fossil && mkdir $$workspace$$/tree && fossil open $$workspace$$/clone.fossil $$checkin$$ --chdir $$workspace$$/tree --nosync && cd $$workspace$$/tree && crystal build tools/wasm-root/wasm_root.cr -o $$workspace$$/wasm_root && $$workspace$$/wasm_root make $$workspace$$/wasm-root && crystal build tools/try_it/try_it.cr -o $$workspace$$/try_it && crystal build tools/browser-rootfs/ci_shims.cr -o $$workspace$$/ci_shims && $$workspace$$/ci_shims link $$workspace$$/shims --root $$workspace$$/wasm-root && nice -n 19 ionice -c3 crystal spec spec/try_it_blocks_spec.cr && nice -n 19 ionice -c3 $$workspace$$/try_it --only c-u-1 --root $$workspace$$/wasm-root --work $$workspace$$/try-it-work"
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
