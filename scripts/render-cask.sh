#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:?Usage: render-cask.sh <version> <sha256>}"
SHA256="${2:?Usage: render-cask.sh <version> <sha256>}"
VERSION="${VERSION#v}"

cat <<EOF
cask "gmessage" do
  version "${VERSION}"
  sha256 "${SHA256}"

  url "https://github.com/mmeyers830/gmessage/releases/download/v#{version}/GMessage-#{version}-universal.zip"
  name "GMessage"
  desc "Native macOS SwiftUI client for Google Messages (SMS, MMS, and RCS)"
  homepage "https://github.com/mmeyers830/gmessage"

  depends_on macos: ">= :sonoma"

  app "GMessage.app"

  postflight do
    system_command "/usr/bin/xattr",
                   args: ["-dr", "com.apple.quarantine", "#{appdir}/GMessage.app"],
                   must_succeed: false
  end

  zap trash: [
    "~/Library/Application Support/GMessage",
    "~/Library/Preferences/com.gmessage.mac.plist",
  ]
end
EOF
