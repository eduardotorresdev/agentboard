---
name: release
description: Publish a new Mac release of the app (signed, notarized AgentBoard.dmg on GitHub Releases) that friends download and that installed copies update to. Use when the user asks to release, ship, publish or "subir" a new version, or to bump the version.
---

# Releasing a new version

`scripts/release <x.y.z>` does the whole thing: builds the app (`scripts/build-app`), signs every
program with the Developer ID (hardened runtime), makes `dist/AgentBoard.dmg`, notarizes and staples
it, and creates the GitHub release `v<x.y.z>` with the dmg. The latest always downloads from
https://github.com/eduardotorresdev/agentboard/releases/latest/download/AgentBoard.dmg

## Steps

1. Pick the version: the last tag plus one (`gh release list -L 1`). Patch for fixes, minor for
   features. It must be higher than the last one, or installed apps won't offer it.
2. Everything committed and pushed to `main` on origin: the script refuses a dirty tree or a HEAD
   that isn't on a remote branch (the release is tagged on HEAD). Ask the user before committing
   changes that aren't yours.
3. Run `scripts/release <x.y.z>` (takes ~5 min: build, then Apple's notary service). Log to a file
   and read its tail; it ends with the release URL.
4. Check: `curl -sL -o /dev/null -w "%{http_code} %{size_download}\n" <latest download URL>` gives 200
   and ~14 MB.
5. Sign the Linux hosts: `gh workflow run release --ref main -f version=<x.y.z> -f sign_only=true`.
   It adds `SHA256SUMS` and `SHA256SUMS.sig` (the key is only in GitHub's secrets); hosts update
   only to a signed release. `gh workflow run release -f version=<x.y.z>` instead does steps 3 to 5
   on GitHub.

`scripts/release <x.y.z> --no-publish` stops at a notarized `dist/AgentBoard.dmg`, for trying it first.

## How installed apps update

A released app (signed by the team) checks the latest release at launch and every 6 h
(`AppUpdate.swift`). A higher tag shows "Atualização disponível" at the top of the sidebar footer;
the click runs `Resources/update.sh`: download, verify team and notarization, swap the app in
place, `AgentBoardCore --take-over` (agents keep running), reopen. Builds from `./run` and `./install`
never check.

## Once per Mac (already done on Eduardo's)

- "Developer ID Application" certificate, team K3HGB23928, in the login keychain
  (`security find-identity -v -p codesigning`). The script signs by its hash: the name's "é" breaks
  lookup by name.
- Notary credentials: `xcrun notarytool store-credentials agentboard --apple-id <id> --team-id K3HGB23928`
  with an app-specific password from account.apple.com. Check with
  `xcrun notarytool history --keychain-profile agentboard`.

## When it fails

- Notarization "Invalid": `xcrun notarytool log <submission id> --keychain-profile agentboard`.
- "no Developer ID" / "no notarytool profile": redo the once-per-Mac step above.
- Release built for Apple Silicon (arm64) only.
