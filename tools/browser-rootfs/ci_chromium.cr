# The launcher ci_shims' chromium-browser shim runs inside a root:
# /usr/local/bin/ci-chromium, a one-line exec of Alpine's real binary.
# Chromium finds its helpers beside its own path, and Alpine's launcher
# beside readlink -f $0, so neither can stand at the shim's path; this file
# is what stands there instead. `ci_shims make` and `wasm_root make --reader`
# both write it, so a root made by either has it (browser_rootfs make's
# alone does not).
module CiChromium
  PATH = "/usr/local/bin/ci-chromium"
  TEXT = "#!/bin/sh\nexec /usr/lib/chromium/chromium \"$@\"\n"

  def self.write(root : ::Path) : Nil
    file = root / PATH.lchop("/")
    Dir.mkdir_p(file.parent)
    File.write(file, TEXT)
    File.chmod(file, 0o755)
  end
end
