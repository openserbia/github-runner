#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 OpenSerbia
# SPDX-License-Identifier: MIT
set -euo pipefail

# Resolve one stable GitHub release and both of its Linux tarball digests.
gh api repos/actions/runner/releases/latest | jq -er '
  def digest($name):
    [.assets[] | select(.name == $name) | .digest]
    | if length == 1 and (.[0] | type == "string" and test("^sha256:[0-9a-f]{64}$"))
      then .[0] | ltrimstr("sha256:")
      else error("missing or invalid SHA-256 for " + $name)
      end;

  if .draft or .prerelease or (.tag_name | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$") | not)
  then error("expected a stable actions/runner release")
  else
    (.tag_name | ltrimstr("v")) as $version
    | digest("actions-runner-linux-x64-" + $version + ".tar.gz") as $x64
    | digest("actions-runner-linux-arm64-" + $version + ".tar.gz") as $arm64
    | "version=\($version)\nsha_x64=\($x64)\nsha_arm64=\($arm64)"
  end
'
