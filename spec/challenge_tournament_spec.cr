require "./spec_helper"
require "json"

CHALLENGE_CHROMIUM_BIN = spec_chromium

describe "site tournament and challenge (headless)" do
  if bin = CHALLENGE_CHROMIUM_BIN
    wasm32_it "runs a seeded tournament, replays a fight, passes level 1, and fits 360px" do
      output = IO::Memory.new
      errors = IO::Memory.new
      status = Process.run("node", ["spec/support/challenge_tournament_check.mjs", bin], output: output, error: errors)
      status.success?.should be_true, "challenge_tournament_check.mjs failed: #{output}\n#{errors}"
      JSON.parse(output.to_s)["ok"].as_bool.should be_true
    end
  else
    pending "tournament and challenge headless check (no browser found via ci.cr --chromium or chromium, chromium-browser, google-chrome, google-chrome-stable)"
  end
end
