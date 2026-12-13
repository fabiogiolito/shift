# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Shift is a native macOS app (SwiftUI) that runs coding tasks in parallel using installed coding agents (Claude Code, Codex). One task = one Git worktree + branch + agent session + dev server. An iOS companion app follows and steers tasks from a phone; all the work stays on the Mac. Product brief: `docs/BRIEF.md`. Architecture and rules: `docs/ARCHITECTURE.md`. Per-feature specs: `docs/specs/`. `docs/` also holds the website (published to GitHub Pages); everything else in it is local only (gitignored, not in the public repo) and may be missing in a fresh clone.

## Commands

```sh
cd Core && swift test                          # all core tests
cd Core && swift test --filter GitServiceTests # one test class
scripts/build.sh                               # generates Shift.xcodeproj (xcodegen) and builds; prints the Mac .app path, last
                                               # if iOS/ or Core/ changed against main, also builds the iOS app and launches it in the booted simulator (not when run as the `Shift` build target: `ShiftMobile` has its own)
scripts/build.sh --ios                         # the same, whatever changed
open build/Build/Products/Debug/Shift.app
scripts/build.sh --release build-release       # Release build (the only one that checks for updates)
scripts/release.sh --publish                   # both apps. On main, clean tree: the Mac's next patch version, AI-written notes, build, sign,
                                               # notarize, publish the Mac app, and upload the iPhone app to TestFlight at its own version, same build
scripts/release.sh --ios-version 1.1 --publish # the same, with a new iPhone version
scripts/release.sh --mac --publish             # the Mac app only (GitHub release + appcast), nothing to TestFlight
scripts/release.sh --ios --publish             # the iPhone app only, to TestFlight: keeps its current version, next build number
scripts/release.sh --ios 1.1 --publish         # the iPhone app only, at a new version
scripts/release.sh 0.2.0 notes.md              # explicit Mac version and notes; without --publish, stops before going online
```

Which one to run: "release the Mac app" / "new Mac version" → `--mac`; "TestFlight", "iOS" or "iPhone/mobile app" alone → `--ios`; "release", "both" or "Mac and iOS" → no flag. The apps have their own versions (`project.yml`: the Mac's is the project's `MARKETING_VERSION`, 0.2.x with GitHub tags v0.2.x; the iPhone's is the `ShiftMobile` target's, from 1.0 on the App Store). Every release takes the next build number, shared by both apps.

Releasing, signing and the Sparkle key: `docs/RELEASING.md`.

`Shift.xcodeproj` is generated from `project.yml` and is not checked in. New files under `App/` and `iOS/` are picked up on the next `scripts/build.sh`. To run on a real iPhone, open the project and run the `ShiftMobile` target from Xcode (its team is set in `project.yml`).

A simulator build talks to its own Mac build, with no pairing: `scripts/build.sh` launches it with `SIMCTL_CHILD_SHIFT_SERVER=http://127.0.0.1:<port>?token=<token>`, read in Debug builds as `SHIFT_SERVER`. An iOS Simulator build target gets the same variable from `AppModel`. The port and token are the files `remote-port` and `remote-dev-token` in that Mac build's `SHIFT_HOME`. The token only works straight over loopback.

The iPhone app has a demo of its own for App Review: Try the Demo on its pairing screen shows `iOS/Demo.json` (made from `AppModel.promo()` by `DemoSnapshotTests`) with nothing sent anywhere. A Debug build launched with `SHIFT_DEMO=1` starts in it, without its banner, and `SHIFT_OPEN` opens a screen: `scripts/ios-screenshots.sh` takes the App Store screenshots that way. App Store steps and listing copy: `docs/RELEASING.md`.

Two local Mac builds pair with each other over loopback, without Tailscale: launch one with `SHIFT_HOME=<a>` and `SHIFT_ADD_PEER=http://127.0.0.1:<b's remote-port>?token=<b's remote-dev-token>` (Debug only), the other with `SHIFT_HOME=<b>`. Across real Macs, Settings > Computers lists the owner's other Macs from `tailscale status` and connects with one click: it asks Shift there on its fixed discovery port (`RemoteServer.discoveryPort`, 47823, Debug 47824), which shows an Allow alert. A pasted link for another Shift on the same Mac is rewritten to loopback.

Debug builds add a demo project on launch (`DemoProject`, in that build's `SHIFT_HOME`): a Next.js "Hello World" with four tasks: one making the background blue, one making the text red, one with a sample open pull request, and one merged through a pull request, for testing the servers on main and on tasks, and their previews, and pull request states, on Mac and iOS. It starts over when it's removed or all its tasks are merged. `SHIFT_PREVIEW` builds skip it.

## Layout

- `Core/` — shared Swift package, no SwiftUI. Target `ShiftProtocol` builds for macOS and iOS: models, plain data, transcript parser, wire messages (`Wire.swift`, with `TaskIDMap`), and the client of one Mac's server (`ShiftClient`); no Process or AppKit. Target `ShiftCore`, Mac only and re-exporting it: service contracts, services, orchestrator, `Remote/` (the server phones and other Macs connect to, which only uses `AppModel`). `Orchestrator/Peers.swift`: other Macs this one is paired with, whose projects `AppModel` lists beside its own (negative task IDs) and sends commands to; its stored `projects`/`tasks` stay this Mac's only.
- `App/` — macOS SwiftUI app, target `Shift`. Talks only to `AppModel`.
- `iOS/` — iOS SwiftUI app, target `ShiftMobile`. Imports only `ShiftProtocol`, and talks only to `RemoteModel`, which wraps one `ShiftClient` per paired Mac and merges them. Also compiles `StatusIcon`, `MarkdownText` and `EmptyState` from `App/Views/Shared/`.
- `Core/Sources/ShiftCore/Models/Services.swift` — the contracts between orchestrator and machinery. Read this first.
