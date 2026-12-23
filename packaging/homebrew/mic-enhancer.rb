# frozen_string_literal: true

# Mic Enhancer - Homebrew Cask.
#
# This file is the checked-in source of truth. scripts/release/gen-cask.sh
# writes a copy with the real `version` and `sha256` next to the release
# archive, and that copy is uploaded to the GitHub Release, where the tap's
# sync workflow picks it up. There is no second hand-maintained copy.
#
# The seeded version is 0.0.0 with an all-zero sha256, so an unreleased copy
# cannot install anything: the URL 404s, and if it somehow resolved, checksum
# verification fails. The tap's sync refuses to publish a file in that state.
#
# There is no Apple Developer ID: the release is ad-hoc signed and not
# notarised, which is why this lives in its own tap rather than homebrew/cask.

cask "mic-enhancer" do
  version "0.0.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"

  url "https://github.com/dmytro-yevs/mic-enhancer/releases/download/v#{version}/MicEnhancer-v#{version}-macos-arm64.zip"
  name "Mic Enhancer"
  desc "Menu bar virtual microphone with noise reduction and auto volume"
  homepage "https://github.com/dmytro-yevs/mic-enhancer"

  livecheck do
    url :url
    strategy :github_latest
  end

  # The release builds a single arm64 slice, not a universal binary.
  depends_on arch: :arm64
  depends_on macos: :sonoma

  # The Core Audio HAL plug-in (MicEnhancerDriver.pkg) has to live in
  # /Library/Audio/Plug-Ins/HAL, owned by root, and coreaudiod has to restart to
  # load it, so it ships as an installer package: Homebrew runs `installer` with
  # sudo, and the package's postinstall script restarts coreaudiod.
  app "Mic Enhancer.app"
  pkg "MicEnhancerDriver.pkg"

  # ---------------------------------------------------------------------------
  # Quarantine, and the signature
  # ---------------------------------------------------------------------------
  # One script that ships inside the bundle (Contents/Resources/selfsign.sh,
  # checked in at packaging/macos/selfsign.sh) does two jobs:
  #
  # 1. It removes com.apple.quarantine from this bundle only. Homebrew
  #    quarantines every download and `--no-quarantine` is gone.
  #
  # 2. It re-signs the bundle with a self-signed certificate generated once on
  #    this machine. macOS ties the microphone permission to the code signature;
  #    an ad-hoc signature changes with every build, a certificate does not, so
  #    the permission survives upgrades. A signing failure aborts installation.
  #
  # `/bin/bash <script>` rather than executing it directly: the bundle is still
  # quarantined at this point. The step runs in Homebrew's sandbox; it may write
  # only the app and the support directory that holds the signing keychain.
  postflight_steps do
    run "/bin/bash",
        args:           ["{{appdir}}/Mic Enhancer.app/Contents/Resources/selfsign.sh", "{{appdir}}/Mic Enhancer.app"],
        writable_paths: ["~/Library/Application Support/dev.micenhancer.app"]
  end

  # On `brew upgrade`/`reinstall`, Homebrew moves the installed app back to
  # staging. If an earlier failed upgrade already removed it, that move aborts
  # the upgrade. A placeholder gives the move something to find, so a broken
  # state heals on the next upgrade instead of needing `--force`.
  uninstall_preflight_steps do
    unless_path_exists "Mic Enhancer.app", base: :appdir do
      mkdir_p "Mic Enhancer.app/Contents/MacOS", base: :appdir
    end
  end

  # Homebrew runs this after the `uninstall` directives below have removed the
  # driver, so the restarted coreaudiod drops Enhanced Microphone.
  uninstall_postflight_steps do
    run "/usr/bin/killall",
        args:         ["coreaudiod"],
        sudo:         true,
        must_succeed: false
  end

  # `pkgutil` removes the files of the driver package's receipt with sudo;
  # `delete` also covers a copy installed by hand with `make install-driver`.
  uninstall quit:    "dev.micenhancer.app",
            pkgutil: "dev.micenhancer.driver",
            delete:  "/Library/Audio/Plug-Ins/HAL/MicEnhancer.driver"

  # `brew uninstall` keeps the signing certificate, which is what lets a later
  # reinstall keep the microphone permission. `zap` removes it, the app's data
  # and the permission itself; a later install then asks again.
  zap script: {
        executable:   "/usr/bin/tccutil",
        args:         ["reset", "All", "dev.micenhancer.app"],
        must_succeed: false,
      },
      trash:  [
        "~/Library/Application Support/dev.micenhancer.app",
        "~/Library/Caches/dev.micenhancer.app",
        "~/Library/HTTPStorages/dev.micenhancer.app",
        "~/Library/Preferences/dev.micenhancer.app.plist",
        "~/Library/Saved Application State/dev.micenhancer.app.savedState",
      ]

  caveats <<~EOS
    Mic Enhancer is not notarised by Apple: the project has no Apple Developer ID.
    On install this cask removes the quarantine attribute from Mic Enhancer.app
    and re-signs it with a certificate generated on this Mac, kept in
    ~/Library/Application Support/dev.micenhancer.app and never sent anywhere.
    Updates are signed with the same certificate, so macOS keeps the microphone
    permission. `brew uninstall --zap` removes the certificate.

    The cask also installs the Enhanced Microphone audio driver into
    /Library/Audio/Plug-Ins/HAL (this needs your password) and restarts
    coreaudiod, so audio drops out for a second on install and uninstall.

    Open Mic Enhancer from the menu bar, pick your physical microphone, then
    choose Enhanced Microphone as input in Zoom, Meet, Discord or any other app.
  EOS
end
