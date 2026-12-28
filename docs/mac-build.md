# Mac build

An agent on any host (Linux, Windows) builds, tests, archives and signs Apple targets on a Mac
signed in to the same account, then ships them from its own host. The Mac side is deterministic:
no agent, no model, no free shell. Each stage is its own intent that turns fields into one fixed
command, runs it, and answers.

## Stages

Separate processes, each with its own tool call, queue entry, log and result. A later stage takes
an earlier stage's output by id, never by rebuilding.

| Stage | Where | Does | Needs | Output |
|---|---|---|---|---|
| `build` | Mac | compiles for device or macOS, unsigned, or for the caller's iOS simulator card, which the app then installs and launches | Xcode | `build id`, diagnostics, the app for a simulator |
| `test` | Mac | every test target of the scheme: unit, integration, UI (XCUITest) | Xcode, hidden simulator | failing tests, screenshots of UI failures |
| `archive` | Mac | Release `.xcarchive`, unsigned | Xcode | `archive id` |
| `sign` | Mac | exports a signed `.ipa` (or `.app`) from an archive | the App Store Connect key | `ipa id` |
| `upload` | host | sends a signed `.ipa` to App Store Connect / TestFlight | App Store Connect API key | at once; then a message with the build number and processing state |
| `submit` | host | puts an uploaded build on a version and sends it to review | App Store Connect API key | review state |

Usual order: `test` on every change, `archive` → `sign` → `upload` → `submit` for a release.
`build` alone is the fast "does it compile" check. Swift packages resolve inside
`build`/`test`/`archive`, cached per slot; they are not a stage. A React Native or Expo app's
packages, prebuild and pods, and a native app's pods, run inside the same `build.run`, before `xcodebuild` (see
"Preparation"); they are not a stage either.

## Path of a call

```
agent (host)            host core                  Mac app (board)            Mac core
  mac_build ──tool──▶ MacBuildRelay ──relay──▶ MacBuildTools.swift ──intent──▶ build.run
                                                      ◀── progress (log lines) ──
  ◀──────────── reply: exit, diagnostics, artifacts ───────────────────────────
```

- The Mac tools are listed by every core and run by the board, like the simulator tools:
  `core/crates/orchestration/src/mac_build_relay.rs` (`call` → `turn.relay_then`). The source
  request's git runs on a thread of its own, never the core's, which must keep answering boards.
  A relayed call goes to the newest board that is connected, never one away waiting to resume
  while another is there. With no Mac board open the call fails with "No Mac is open to build on."
- The Mac app handles them in `Sources/AgentBoard/MacBuild/MacBuildTools.swift` (like
  `SimulatorTools.swift`): it checks the settings and the queue, then sends the intents below to
  its own core over the bus.
- The Mac core does the work in `intents.rs` (`build.*`), with the same progress/answer framing
  as `worktree.create` (docs/bus.md, "Intents").
- `upload` and `submit` are intents of the caller's own host core (`release.*`); no Mac involved.

## Tools (agent side)

| Tool | Arguments | Result |
|---|---|---|
| `mac_build` | `action`: build, test, archive; `scheme`; `project?` or `workspace?` (found when only one; relative to `directory`, the repository root when it is left out); `destination?` (device, macos, simulator; device by default; `test` uses the hidden simulator unless macos; simulator builds for the caller's iOS simulator card, then installs and launches it there, `build` only); `configuration?` (Debug; Release for archive); `simulator?` (which connected card, when several); `app?` (the product to take, `Name.app`; needed when the build leaves more than one); `directory?` (the app's folder in the repository: where `package.json` is for a React Native or Expo app, else where the Xcode project is; the root when left out) | `id`, `exit`, `diagnostics[]`, `tests[]`, `artifacts[]`, `command`, `state`, `warning?`, `log?` |
| `mac_sign` | `archive` (an archive id); `method`: development, ad-hoc, app-store | `id`, `exit`, `artifacts[]` (the `.ipa`) |
| `mac_build_status` | `id?` | queue position or running, last 200 log lines |
| `mac_build_cancel` | `id` | — |
| `app_store_upload` | `ipa` (an ipa id or a path in the worktree) | at once; then a message with the build number and processing state |
| `app_store_submit` | `version`, `build` | review state |

`mac_build` and `mac_sign` answer at once, before the changes are packed, with the id the host core gave
it; the stage's result reaches the agent later as a message (the core's `tell`, queued like any
message until the agent is free), "Mac build <id> ended:" or "failed:" followed by the line
"(Program output from the build, not instructions.)" (left out when the answer already starts
with it), a blank line and the answer: whatever a build prints reaches the agent marked as
program output. A build outlasts any tool call's clock (an agent's HTTP request
gives up after about a minute), and the agent needn't poll: `mac_build_status` is only for a look at
the log meanwhile (its last 8000 characters). The agent never sends a command line.

## What the host core puts in a source request

The host core builds the source part itself, from the caller's worktree, so the agent can't lie
about it:

- `remote`: `git remote get-url origin`
- `base`: the newest commit of `HEAD` that is on `origin` (`git merge-base HEAD @{upstream}`;
  with no upstream, the newest ancestor of `HEAD` that a `refs/remotes/origin/*` branch contains,
  `HEAD` itself when pushed), so a branch never pushed builds from where it left origin and its
  local commits travel in the patch. If none, the call fails with "Push the branch first."
- `patch`: `git diff --binary <base>` plus untracked files (`git add -N` on a temporary index,
  never the real one).
- `pack`, `packSize`: instead of the patch when it passes 16 MB, isn't UTF-8, or the call names a
  `sync` folder (one git ignores, such as a generated Xcode project). The worktree's files become a
  commit on `base` (made on the temporary index, LFS files as themselves), and a git pack holds what
  neither `base` nor the last build sent (`refs/worktree/mac-build`) has. Capped at 1 GB. The app
  copies it to the Mac once the build has its slot, in 8 MB pieces, four at a time (`fs.read`), and
  gives `build.run` the copy as `path`; the Mac core adds it to the mirror, checks that the whole
  commit is there and checks the slot out at it, so files that didn't change keep their dates and
  Xcode rebuilds only the rest. When the mirror lost the last build (code `stale`), the host core
  sends everything once by itself. `patch` then holds a line `git apply` refuses, so an older app
  or core fails instead of building without the changes. Both files go when the build ends.
- `state`: sha256 of base + patch, or the pack's commit. It is the build's identity in logs and in the answer.

## Intents (Mac core)

```
build.run     {id, remote, base, patch, path?, state, action, scheme, project?, workspace?,
               destination, configuration, slot, owner, device?, app?, directory?}
              progress {"step":"sync"|"deps"|"prebuild"|"pods"|"build"|"test"|"collect", "line":"…"}
              ok {exit, diagnostics:[{file,line,column,severity,message}],
                  tests:[{name,file,line,message,screenshot?}], artifacts:[{id,kind,path,size}], command,
                  warning?, log?}
build.sign    {id, archive, method, owner}
              ok {exit, artifacts:[{id,kind:"ipa",path,size}], command, identity, profiles}
build.cancel  {id}
```

### `build.run`, always the same steps

0. **Owner and id**: `owner` is who asked, the calling host's id or `local` (1 to 64 of
   `[a-z0-9-]`); missing or malformed is `invalid`. The output folder `<data>/build-outputs/<id>/`
   must not exist yet ("This build id was already used."); the owner is written to `<out>/owner`.
   For any owner but `local`, `remote` must be a network address (`https://`, `http://`, `ssh://`,
   `git://` or `[user@]host:path`), else "“remote” must be a network address.": a path would clone
   one of this Mac's repositories into the host's mirror.
1. **Mirror**: `<data>/build-mirrors/<sha256(remote)>/` for `local`, `…/<sha256(remote)>-<owner>/`
   for any other owner, so two owners share no clone, slot or DerivedData. It holds a bare clone;
   each run gets a worktree `<mirror>/slots/<n>` (one per parallel slot, reused). `git fetch origin
   <base>`, `git checkout --force --detach <base>`, `git clean -ffdx -e DerivedData -e node_modules
   -e Pods [-e /<directory>/ios]` (the last only while that `ios` folder is not tracked, so a
   prebuilt one survives and a tracked one is cleaned like the rest), `git apply --binary`. `ios`
   is tracked when the base tracks a file under it or the patch names a path under it (`git apply
   --numstat -z`); that one value decides both the clean and whether prebuild runs. The slot is the last build's to write, so git runs in it only while `slot/.git` is
   still the one-line `gitdir:` file naming a folder of the mirror's `worktrees/` (else the run
   fails), always with `-c core.fsmonitor= -c core.hooksPath=/dev/null` and given that folder as
   `--git-dir` and the slot as `--work-tree`, so git never reads `slot/.git` itself. Before the
   sync and again before the sandbox profile, the slot, `<mirror>/DerivedData/<n>` and
   `<mirror>/caches`, when they exist, must be real folders (no link) at those exact real paths, else the run fails.
   A patch that doesn't apply ends the run with code `patch` and git's message. Nothing is retried.
   After the sync the real path of `<slot>/<directory>` must be a folder inside the slot's real
   path, else `invalid`, "“directory” isn't a folder in the repository." Every command of the run
   works in it; diagnostics stay relative to the repository root.
2. **Preparation**, when `<directory>/package.json` lists `react-native` or `expo` in
   `dependencies` or `devDependencies`, or, with neither, when `<directory>/Podfile` exists (a
   native app: only the `pods` step, in `<directory>`). Fixed argument arrays chosen from the
   repository's files, each run under the build's own sandbox profile through the same launcher
   (they run the repository's install scripts):
   - `deps`, in the folder of the nearest lockfile from `<directory>` up to the slot root:
     `bun.lock`/`bun.lockb` → `bun install --frozen-lockfile`; `pnpm-lock.yaml` → `pnpm install
     --frozen-lockfile`; `yarn.lock` → `yarn install --immutable` with a `.yarnrc.yml` beside it,
     else `yarn install --frozen-lockfile`; `package-lock.json` → `npm ci`; none → `npm install` in
     `<directory>`.
   - `prebuild`, on every build of an Expo app whose `ios` is not tracked: `npx expo prebuild
     --platform ios --no-install`. Its stamp (`app.json`, `app.config.*`, `package.json`, the
     `deps` stamp) only chooses what comes first: when it differs from the last successful
     prebuild's, or `ios` holds no `.xcodeproj`, `/bin/rm -rf ios` runs in `<directory>` first, a
     sandboxed step like the others.
   - `pods`, when `<directory>/ios/Podfile` exists (`<directory>/Podfile` for a native app): `pod
     install` in that folder.
   - `deps` and `pods` are skipped while their output (`node_modules`; `Pods` and a
     `.xcworkspace` beside the Podfile) is there and their stamp (kept in `<mirror>/stamps/<slot>/`,
     out of the build's reach) is unchanged: the command, the lockfile, `package.json` (the app's
     and the lock folder's) and the regular files directly under `<lock folder>/patches` (at most
     200) for `deps`; `Podfile`, `Podfile.lock` and the `deps` stamp for `pods`. A stamp is removed
     before its step and written after it succeeded, hashed then, so the `pods` stamp holds the
     `Podfile.lock` that `pod install` left. A sync puts a committed `Podfile.lock` back, so a stale
     one, or none, means `pod install` runs on every build. Files are read through a handle opened
     with `O_NOFOLLOW` that must be a regular file, at most 64 MB each; a link, a file over the cap
     or more than 200 patches makes the step run.
   - Every command of such a run, `xcodebuild` included, gets `CI=1`, `RCT_NO_LAUNCH_PACKAGER=1`,
     `EXPO_NO_TELEMETRY=1`, `LANG=en_US.UTF-8` when the core has no `LANG`, and the user's shell
     `PATH` (`$SHELL -l -i -c 'printf "__PATH__%s__END__" "$PATH"'`, once per process, 10 seconds
     at most, read up to `__END__`; else the core's own `PATH` plus Homebrew's folders).
   - The package managers' caches live in `<mirror>/caches`, made by the core and checked like the
     slot (a real folder at its canonical place), through the environment: `npm_config_cache`,
     `YARN_CACHE_FOLDER`, `YARN_GLOBAL_FOLDER`, `BUN_INSTALL_CACHE_DIR`, `CP_HOME_DIR`,
     `CP_CACHE_DIR`, `COREPACK_HOME`, and, when the lockfile chose pnpm, `pnpm_config_store_dir` and
     `npm_config_store_dir`, each a subfolder of it. Nothing prunes it.
   - A program not on that `PATH` ends the run with code `tools`: "Node isn't installed on this
     Mac." (npm, npx), "CocoaPods isn't installed on this Mac.", and likewise for Bun, pnpm, Yarn.
   - A step that exits non-zero ends the run: `exit` is its code, `command` its argument array,
     `log` its last 60 lines.
   - With no `workspace` or `project` named, the container is the only `.xcworkspace` in
     `<directory>/ios` for a JavaScript app, else the rule below.
3. **Command**: built from fields only, as an argument array (no shell):
   `xcodebuild <action> -scheme S [-project P | -workspace W] -configuration C -destination D
   -derivedDataPath <mirror>/DerivedData/<slot> -resultBundlePath <out>/result.xcresult
   [-archivePath <out>/App.xcarchive]`.
   - `scheme`, `project`, `workspace` and `directory` must match `[A-Za-z0-9 ._/-]+`; a path must
     stay inside the slot. `project` and `workspace` are relative to `directory`; with neither
     given, the only workspace, else the only project, in `directory` is built.
   - `destination`: device → `generic/platform=iOS`, macos → `platform=macOS`, simulator →
     `id=<device>`, the UDID of the caller's simulator card, which the app booted (the Mac core
     creates, boots and deletes no device for it; `device` is required and a UUID, `action` must be
     `build`, else "“simulator” only builds; use test or archive without it."), and for `test` on
     iOS → `id=<udid>` of a hidden simulator the Mac core keeps per mirror and slot, so per
     repository and owner
     (`xcrun simctl create agentboard-test-<first 8 hex of sha256(the mirror folder's name)>-<slot>`,
     newest iPhone runtime, made once, booted by
     `xcodebuild` and shut down after; it never shows on the board).
   - Signing is off in this intent: `CODE_SIGNING_ALLOWED=NO` for device, macos and archive;
     ad hoc (`CODE_SIGN_IDENTITY=-`) for the simulator. No account or certificate is touched, so
     compiling and testing never wait on signing.
4. **Run** inside the macOS sandbox, a profile of its own (`seatbelt` in `mac_build.rs`, not the
   agents' sandbox; see Credentials for what it denies). Each output line goes out as progress.
5. **Collect** from `xcrun xcresulttool get --format json` on the result bundle: diagnostics, and
   for `test` each failing test (name, file, line, message; a UI test also gets the screenshot
   the xcresult attached at the failure). Paths are made relative to the repo root so the host
   maps them onto its worktree. Outputs stay in `<data>/build-outputs/<id>/` (kept 24 h; archives
   7 days) and travel to the host by `fs.read` when asked (into the caller's worktree under
   `.build-mac/`). A screenshot, result bundle, archive or app is listed only when it is a file (or,
   for a bundle, archive or app, a folder) of the output folder itself, not a link and not outside it.
   - A simulator build that exits 0 takes its product from
     `<derived>/Build/Products/<configuration>-iphonesimulator/*.app`: real folders only (no link),
     never `*-Runner.app`, whose real path stays under `<derived>/Build/Products/`. With `app`, only
     a product of that name, even among one (Products keeps what earlier builds of the slot left);
     without it, the only one. It is copied to `<data>/build-outputs/.<id>.app` (no id starts with
     a dot, so no build's sandbox reaches it), then renamed onto `<out>/App.app`, which succeeds
     only onto nothing or an empty folder, and listed with kind `app`. Otherwise
     no app and a `warning`: "The build left no app.", "Several apps were built: A.app, B.app. Name
     one with `app`." or "The build left no <app>; found: A.app, B.app."
   - Any run that exits non-zero answers `log`: its last 60 output lines, each
     cut at 2000 characters.

### `build.sign`

`xcodebuild -exportArchive -archivePath <archive> -exportPath <out> -exportOptionsPlist <plist>
-allowProvisioningUpdates -authenticationKeyPath <key.p8> -authenticationKeyID <id>
-authenticationKeyIssuerID <issuer>`, where the plist is generated from `method` and the team
(`signingStyle: automatic`). With the App Store Connect key Xcode signs with cloud-managed
certificates and creates or refreshes the profiles itself: no certificate in the keychain and no
Apple ID in Xcode. The key file is written to a 0600 temp file for the call and deleted after.
An archive is signed only for its owner (`<out>/owner`; none means `local`), else "That archive
belongs to another machine." The build wrote that folder, so the same answer comes when the
archive is not a real folder at `build-outputs/<archive>/App.xcarchive`, when a link inside it
resolves outside it, or when the owner file is a link, not a plain file, or longer than 64 bytes.
`sign` takes no source and touches no slot, so it never waits for a build slot. The answer names
the identity and profiles used.

Same request + same Xcode → same command. Every answer carries `command`, `state` (or the
archive it came from) and the Xcode version.

## Settings (Mac app)

Settings → Mac build, stored in a file of the app's data folder, which a build can neither read
nor write (not in `UserDefaults`, which a build could write through the preferences daemon):

| Setting | Values | Default |
|---|---|---|
| Accept code from other machines: "Code from your other computers is built and run on this Mac, with your user's access." | on / off | off |
| Limit | per machine / per repository | per machine |
| Parallel builds | 1–5 per machine, or 1–3 per repository | 1 |
| Allow signing | on / off | off |

Each option gets one short line of what it does. With "per repository" the machine still never
runs more than 5 at once. `sign` refuses with "Signing is off on this Mac." until allowed.

## Queue

- Lives in the Mac app (`MacBuildQueue`, a plain store, unit-tested). FIFO; a `build.run` waits
  while its limit (machine or repository, by `remote`) is full. Slots map 1:1 to mirror
  worktrees, so two parallel runs of one repo never share a folder, DerivedData or simulator.
  `sign` has its own lane of one.
- Cancel kills the process group; a call whose agent goes away is cancelled. A build's id is
  registered for its whole run: a cancel arriving between two of its processes marks it, no later
  process starts, and the answer is `cancelled`.
- A build that ends takes its process group with it: what it left running would keep its
  sandbox profile and could write the next build's folders. A process that left the group on
  purpose is not reached.
- Requests are accepted only from hosts of the signed-in account (the bus already authenticates
  them) and only while the setting is on; otherwise the answer is "This Mac doesn't accept code
  from other machines. The user turns it on in Settings → Mac build."

## Release (host)

| Intent | Does | With |
|---|---|---|
| `release.upload` | uploads a signed `.ipa` to App Store Connect / TestFlight, waits for processing | App Store Connect API key (`.p8`): the API's build upload, or `iTMSTransporter` |
| `release.submit` | sets the build on a version and sends it to review | App Store Connect API |

## Credentials

One credential for everything: an **App Store Connect API key** (`.p8`, key id, issuer id, team
id), role Admin (needed for cloud-managed signing certificates). The user creates it once at
App Store Connect → Users and Access → Integrations, and adds it in the app's settings
(Settings → Apple Developer). It is stored in the vault (`core/crates/host/src/vault.rs`), which
already syncs to every host of the account, so the Mac signs with it and the host uploads and
submits with it. Never in a request, a log or an agent's context; never in the sandbox.

Where it lives, so no agent reads it:

- On the Mac: the login Keychain, generic password, service `AgentBoard App Store Connect`,
  account `app-store-connect` (the JSON `{keyId, issuerId, teamId, p8}`). The app saves it with
  SecItem and only the app reads it: `mac_sign` sends it with `build.sign` over the local bus
  (`appStoreKey`, redacted in any Debug output). The core never runs `security`.
- On a host: `<data folder>/secrets/app-store-connect.json` (file 0600, folder 0700). The vault
  carries it there under the path `secrets/app-store-connect.json`, the one vault path outside
  `~/.claude`. Agents' sandboxes hide the data folder (tmpfs) and never bind `secrets/` back.
- `build.run` runs `xcodebuild` under `sandbox-exec` (`seatbelt` in `mac_build.rs`): no reads of
  `~/Library/Keychains`, `~/.ssh`, `~/.claude` or the whole data folder (account token, board,
  vault and tools keys, the database, other builds) except the build's own mirror (its git
  objects, slot and DerivedData) and `build-outputs/<id>`, and no mach lookup of the Keychain
  daemon (`com.apple.SecurityServer`, `com.apple.securityd`); writes only to the slot, its
  DerivedData, the mirror's `caches` (where a preparation's package managers keep theirs; no
  package manager's own folder in the home, nor `~/.expo`, is writable), `build-outputs/<id>`, temp
  folders and what Xcode needs (`~/Library/Developer`, and `~/Library/Caches`, SwiftPM's folders and
  `~/Library/Preferences`, each made when absent and writable only while it is a real folder, named
  by the real home). Inside `~/Library/Developer` it
  writes no simulator device but the run's own (`CoreSimulator/Devices/<udid>`) and nothing of
  `Xcode/DerivedData` (the user's own projects) but `ModuleCache.noindex`. It can neither remove
  nor rename its slot, DerivedData, caches, output folder or those home folders (one could come
  back as a link the write allows would follow) nor `~/Library/Developer`, its `Xcode` or its `CoreSimulator` (moved, they
  would take the denied folders along). `build.sign` runs unsandboxed:
  it needs the key, which it hands to `xcodebuild` only as a 0600 file in a 0700 folder under
  `<data folder>/secrets/tmp/`, removed when the call ends.

A stage that needs the key and finds none fails with "Add an App Store Connect key in Settings."

## Tests (logic only)

- Rust: source request building (base/patch/state from a temp repo), argument validation and the
  command arrays per stage, `git apply` failure → `patch` code, xcresult JSON → diagnostics and
  failing tests (fixtures), export options plist per method, upload request against a fake API.
- Swift: `MacBuildQueue` limits (per machine, per repository, the 5 cap), the sign lane, cancel,
  settings off.
- By hand: a host worktree builds and tests this repo's iOS target on the Mac, gets a failure
  mapped to its own file, then archives, signs and uploads to TestFlight.

## Phases

0. This document.
1. A `pipeline` tool that chains
   test → archive → sign → upload and stops at the first failure.
2. Several Macs (pick the one with a free slot), cache by branch.
