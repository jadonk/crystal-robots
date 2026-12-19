require "./spec_helper"
require "yaml"

# The Pages workflow has been fixed twice by hand-reading YAML (trigger
# branches, then the lld step, since replaced by the pinned root) with each gate independently re-parsing it
# outside the project. Pin its shape here with Crystal's own stdlib YAML
# instead, no outside parser.
describe ".github/workflows/pages.yml" do
  workflow = YAML.parse(File.read(".github/workflows/pages.yml"))

  it "triggers on push to main and dev" do
    # YAML 1.1 parses the unquoted `on:` key as the boolean `true`.
    branches = workflow[true]["push"]["branches"].as_a.map(&.as_s)
    branches.should eq(["main", "dev"])
  end

  it "runs the build job before the deploy job" do
    workflow["jobs"].as_h.keys.should eq(["build", "deploy"])
  end

  it "builds with the gate's pinned reader root, in the exact expected step order" do
    steps = workflow["jobs"]["build"]["steps"].as_a
    steps.size.should eq(11)
    steps[0]["uses"].as_s.should eq("actions/checkout@v4")

    # install-crystal's Crystal only compiles wasm_root and ci_shims.
    steps[1]["uses"].as_s.should eq("oprypin/install-crystal@v1")
    steps[1]["with"]["crystal"].as_s.should eq("1.18.2")

    steps[2]["run"].as_s.should eq("sudo apt-get update && sudo apt-get install -y bubblewrap")

    # A plain failure, named, when bwrap can't make a user namespace.
    steps[3]["id"].as_s.should eq("userns")
    steps[3]["run"].as_s.should eq("bwrap --unshare-user --ro-bind / / true")
    steps[4]["if"].as_s.should eq("failure() && steps.userns.outcome == 'failure'")
    steps[4]["run"].as_s.should contain("kernel.apparmor_restrict_unprivileged_userns")

    steps[5]["run"].as_s.should eq("crystal build tools/wasm-root/wasm_root.cr -o ${{ runner.temp }}/wasm_root")
    steps[6]["run"].as_s.should eq("${{ runner.temp }}/wasm_root make ${{ runner.temp }}/wasm-root --reader")
    steps[7]["run"].as_s.should eq("crystal build tools/browser-rootfs/ci_shims.cr -o ${{ runner.temp }}/ci_shims")
    steps[8]["run"].as_s.should eq("${{ runner.temp }}/ci_shims link ${{ runner.temp }}/shims --root ${{ runner.temp }}/wasm-root")
    steps[9]["run"].as_s.should eq("PATH=${{ runner.temp }}/shims:$PATH ${{ runner.temp }}/shims/crystal run ci.cr -- --with-wasm32 --github-annotations")

    steps[10]["uses"].as_s.should eq("actions/upload-pages-artifact@v3")
    steps[10]["with"]["path"].as_s.should eq("site")
  end

  it "deploys only from main or dev, so a manual run elsewhere never publishes" do
    workflow["jobs"]["deploy"]["if"].as_s.should eq("github.ref == 'refs/heads/main' || github.ref == 'refs/heads/dev'")
  end

  it "deploys with actions/deploy-pages under the github-pages environment" do
    deploy = workflow["jobs"]["deploy"]
    deploy["environment"]["name"].as_s.should eq("github-pages")
    deploy["steps"].as_a.map(&.["uses"].as_s).should eq(["actions/deploy-pages@v4"])
  end
end
