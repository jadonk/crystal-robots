require "./spec_helper"
require "json"

# site/editor/saved-note.js (loadSavedRobots, the editor's whole fetch of
# saved robots): a failure's text is read and shown only for a text/plain 503.
describe "site/editor saved-robots note" do
  if Process.find_executable("node")
    it "loads saved robots, and on failure reads and shows only a text/plain 503's reason; a failed read keeps the status" do
      output = IO::Memory.new
      errors = IO::Memory.new
      status = Process.run("node", ["spec/support/saved_note_check.mjs"], output: output, error: errors)
      status.success?.should be_true, "saved_note_check.mjs failed: #{output}\n#{errors}"
      JSON.parse(output.to_s)["ok"].as_bool.should be_true
    end
  else
    pending "shows only a text/plain 503's reason (needs node)"
  end
end
