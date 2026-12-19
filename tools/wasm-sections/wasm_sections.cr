# wasm_sections: one line per section of a WebAssembly module, so two builds
# of the same source can be compared section by section without moving the
# files between machines.
#
#   crystal run tools/wasm-sections/wasm_sections.cr -- FILE.wasm
#
# Each line: index, section id, its name (the standard name, or a custom
# section's own name), its size in bytes, and the SHA-256 of its contents.
require "digest/sha256"

module WasmSections
  NAMES = %w[custom type import function table memory global export start element code data datacount tag]

  # An unsigned LEB128 number at `at`; returns it and the offset after it.
  def self.leb(bytes : Bytes, at : Int32) : {UInt64, Int32}
    value = 0_u64
    shift = 0
    loop do
      abort "wasm_sections: truncated LEB128 at byte #{at}" if at >= bytes.size
      byte = bytes[at]
      at += 1
      value |= (byte & 0x7f).to_u64 << shift
      break if byte & 0x80 == 0
      shift += 7
      abort "wasm_sections: LEB128 too long at byte #{at}" if shift > 63
    end
    {value, at}
  end

  def self.main(args : Array(String)) : Int32
    path = args.first? || abort("usage: wasm_sections FILE.wasm")
    bytes = File.read(path).to_slice
    abort "wasm_sections: #{path} is not a WebAssembly module" unless bytes.size >= 8 && bytes[0, 4] == Bytes[0, 0x61, 0x73, 0x6d]
    puts "#{path}: #{bytes.size} bytes, sha256 #{Digest::SHA256.hexdigest(bytes)}"
    at = 8
    index = 0
    while at < bytes.size
      id = bytes[at]
      size, start = leb(bytes, at + 1)
      finish = start + size.to_i32
      abort "wasm_sections: section #{index} runs past the end" if finish > bytes.size
      name = NAMES[id]? || "unknown"
      if id == 0
        length, name_at = leb(bytes, start)
        name = "custom:#{String.new(bytes[name_at, length.to_i32])}"
      end
      body = bytes[start, size.to_i32]
      puts "#{index.to_s.rjust(2)} id #{id.to_s.rjust(2)} #{name.ljust(28)} #{size.to_s.rjust(9)} #{Digest::SHA256.hexdigest(body)}"
      at = finish
      index += 1
    end
    0
  end
end

exit WasmSections.main(ARGV)
