require "./spec_helper"
require "json"

LANDING_CHROMIUM_BIN = spec_chromium

describe "site landing (headless)" do
  if bin = LANDING_CHROMIUM_BIN
    wasm32_it "mounts the battle, opens all five layers, and fits 360px" do
      output = IO::Memory.new
      errors = IO::Memory.new
      status = Process.run("node", ["spec/support/landing_check.mjs", bin], output: output, error: errors)
      status.success?.should be_true, "landing_check.mjs failed: #{output}\n#{errors}"
      JSON.parse(output.to_s)["ok"].as_bool.should be_true
    end
  else
    pending "mounts the battle, opens all five layers, and fits 360px (no browser found via ci.cr --chromium or chromium, chromium-browser, google-chrome, google-chrome-stable)"
  end
end
