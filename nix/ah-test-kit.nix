# The Agent Harbor inputs of the suites that drive a real Agent Harbor session
# (CTF-M13: `test_ctf_m13_*` in the `tui` and `gpui-shell` lanes), pinned by
# sha256 and fetched without reading agent-harbor's private source
# (codetracer-pm spec/GUI/Agent-Harbor-Front-End.md, "Running the Agent Harbor
# suites in CI"; decisions 16 (b) and 22).
#
# Two pins, because the test kit carries no `ah`:
#
# - `ah`: agent-harbor's public release tarball. The dev-channel `ah` built
#   from agent-harbor's source embeds internal host names and notes, so the
#   kit does not ship it (codetracer-pm issue
#   2026-12-12-the-first-test-kit-secrets-scan-read-0-because-strings-was-missing.md).
#   0.6.17 approves a permission request itself and answers the inbox's stream
#   and cursor routes 404, so three M13 cases stay pending on it (the spec's
#   "What the release `ah` leaves pending").
# - the kit: `mock-agent` and the e2e scenario files, published by
#   agent-harbor's ct-test-kit workflow at ct-test-kit/<commit>/. `null` until
#   the first kit is published; `scripts/ah-test-inputs.sh` then leaves
#   MOCK_AGENT_BIN and AH_SCENARIO_DIR to the caller, as before.
#
# Each sha256 is the published tarball's own (what `sha256sum` prints and
# what the kit's `.sha256` file holds), checked by a flat `fetchurl` before
# anything is unpacked. A wrong hash is a fetch error that names the URL,
# never an empty directory.
{ pkgs }:
let
  ahRelease = {
    version = "0.6.17";
    url = "https://downloads.agent-harbor.com/linux/v0.6.17/agent-harbor-portable-0.6.17-x86_64-linux.tar.gz";
    sha256 = "2cb175b50486f6ca3a1b50c2601aaa1873d52d456e76567a66b830ec426b11e6";
  };
  kit = null;

  unpacked =
    name: tarball:
    pkgs.runCommand name { } ''
      mkdir -p $out
      tar -xzf ${tarball} -C $out --strip-components=1
    '';
in
{
  ah-release-portable = unpacked "agent-harbor-portable-${ahRelease.version}" (
    pkgs.fetchurl { inherit (ahRelease) url sha256; }
  );
}
// pkgs.lib.optionalAttrs (kit != null) {
  ah-test-kit = unpacked "ah-test-kit-${builtins.substring 0 12 kit.commit}" (
    pkgs.fetchurl {
      url = "https://downloads.agent-harbor.com/ct-test-kit/${kit.commit}/ah-test-kit-x86_64-linux.tar.gz";
      inherit (kit) sha256;
    }
  );
}
