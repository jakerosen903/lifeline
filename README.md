# Life Timeline

A voice-first app: you tell stories from your life, a timeline fills in, and over time it becomes a replayable autobiography in your own voice. Later, family members' timelines can be shared and fused, memory by memory.

**Recording beta.** The iOS app saves the original on this phone. Play it after Finish or from Sessions, even without a transcript. In [Search → Recordings](docs/specs/2026-12-20-recording-search.md), browse by date or find words you said. [AI memory suggestions](#story-processing-in-live-mode) are optional and off by default. See the [beta scope and device checks](docs/specs/2026-12-20-local-beta.md).

New here? Do **First-time setup** below, then read `CONTRIBUTING.md` and `docs/GOOD_FIRST_TASKS.md`. Before you change anything, read `docs/PRINCIPLES.md`. It is the source of truth.

## First-time setup

Target: from a fresh clone to the app running in the Simulator in about 15 minutes, plus download time.

### What you need

- A Mac on **macOS 26 or later**. The app's code package targets macOS 26.
- **Xcode 27.1** (the version in `ios/project.yml`). Install it from the App Store, open it once, and accept the license.
- An **iOS 26 Simulator runtime**. In Xcode: Settings → Components. The owner uses iPhone 17 Pro on iOS 26.3.
- **Homebrew**, to install XcodeGen: <https://brew.sh>.
- **XcodeGen**: `brew install xcodegen`.
- Access to the GitHub repo, and git set up with your GitHub account.

You do **not** need these to start:

- An API key. You only need one for live AI suggestions.
- An Apple Developer account. You need one only to run on a real iPhone.

<!-- TODO(Jake): confirm the minimum macOS. Package.swift says macOS 26; this Mac runs 27.0. Is 26.x enough for Xcode 27.1? -->

### Steps

1. Clone and enter the repo:
   ```bash
   git clone git@github.com:jakerosen903/lifeline.git
   cd lifeline/ios
   ```
2. Make your local config. This file is gitignored. Leave it as it is for the Simulator.
   ```bash
   cp Config/Local.example.xcconfig Config/Local.xcconfig
   ```
3. Generate the Xcode project. The project is gitignored, so a fresh clone does not have it. Run this again whenever `project.yml` changes, or after you pull and Xcode shows missing files.
   ```bash
   xcodegen generate
   ```
4. Open `ios/Lifeline.xcodeproj` in Xcode. Xcode fetches the two Swift packages (GRDB, ZIPFoundation) the first time. Wait for "Resolving packages" to finish.
5. Pick the **Lifeline** scheme and an **iPhone 17 Pro (iOS 26.x)** Simulator in the toolbar.
6. Turn on scripted mode (recommended for your first run): Product → Scheme → Edit Scheme… → Run → Arguments → add `-uiTesting` under "Arguments Passed On Launch".
7. Press **⌘R**. The app opens on "Tell me one story." Past first open, the app shows five tabs (Timeline, People, Places, Things, You) and a record bar above them that says "Tell a story".

### Scripted mode vs live mode

| | Scripted (`-uiTesting`) | Live (no argument) |
|---|---|---|
| Microphone | Not used. A scripted voice "speaks". | Real mic and on-device speech-to-text. |
| Story processing | Scripted answers, no network | On-device prompts and transcription when available. Optional AI suggestions after Finish. |
| Data | Fresh, empty database on every launch | Kept between launches |

Use scripted mode for copy, layout and flow work. Use live mode for real microphone and playback checks.

Other launch arguments you can add next to `-uiTesting` (see `ios/Lifeline/Dependencies.swift`):

- `-uiTesting-localOnly` starts with AI off and a simulated old key. Try the processing controls in Settings with scripted answers. Add `-uiTesting-noKey` to omit the key.
- `-uiTesting-slowFinish` makes the saving indicator easier to inspect. Use `-uiTesting-slowExtract` to see AI progress after saving.
- `-uiTesting-noTranscript` writes playable audio without scripted words.
- `-uiTesting-slow`: a new segment every few seconds, not every second.
- `-uiTesting-speaks`: the app speaks its lines out loud.
- `-uiTesting-seedGuesses`: seed links that Keep guessed, to try the "Assumed" marks and the "Who is this?" sheet.
- `-uiTesting-guessesLanding`: with `-uiTesting-seedGuesses`, leave the latest session's landing open at launch.
- `-uiTesting-contacts <full|limited|notAsked|denied>`: script the contacts and the access to them, so the app never reads your real contacts. With no value, or an unknown one, the access is `notAsked` and a request for it is answered "denied". With `notAsked` named, a request is answered "full".

### Story processing in live mode

Open **You → Settings → Story processing** to save, replace or remove an Anthropic API key. The app stores the key in the iPhone Keychain. A saved key alone never starts processing.

- Turn on **Use AI for new recordings** to ask Anthropic for memory suggestions after you tap Finish. Lifeline saves the recording first. While it looks for moments, you can play the recording or tap **Done** and review suggestions later in Sessions.
- To include earlier stories, check the count under **Skipped recordings**, tap **Process skipped recordings** and confirm. This works even with the switch off and leaves it unchanged. After an interruption or failure, use the same button to retry unfinished work. Opening the app or restoring a backup never starts a retry.

Lifeline sends eligible transcript segments to Anthropic. Audio, photos and your profile stay on the phone during processing. Lifeline skips hidden recordings, material excluded from AI and recordings without a transcript. **Stop processing** stops further work. It cannot recall text already sent.

### Recordings and backups

Open an older story in **Timeline → Sessions** to play or [delete that recording](docs/specs/2026-12-20-recording-deletion.md). Deleting a memory on Timeline keeps the recording. Neither action changes previous exports.

Use **You → Settings → Save archive to Files** to export a copy. Last export changes only after Files reports a successful save of a complete archive. If media is missing or unreadable, you can [save a rescue copy](docs/specs/2026-12-20-backup-validation.md) of what remains. An incomplete copy cannot replace a library. Test a restore on a separate installation before relying on the backup.

### Run the tests

- **Kit tests** (all the logic; fast; no Simulator). This is what CI runs on every PR:
  ```bash
  cd ios/LifelineKit
  swift test --no-parallel
  ```
- **UI tests** (drive the app in the Simulator; slower): in Xcode, pick the Lifeline scheme and press **⌘U**. Or:
  ```bash
  cd ios
  xcodebuild test -project Lifeline.xcodeproj -scheme Lifeline -destination 'platform=iOS Simulator,name=iPhone 17 Pro'
  ```
  The whole UI suite is slow. While you work, run only the classes your change could affect: add `-only-testing:LifelineUITests/<Class>` (for example `ShellUITests`). Run the whole suite once before you open the PR.
- You can also run one kit test from Xcode: open `ios/LifelineKit/Package.swift` in Xcode and click the diamond next to the test.

### Run on a real iPhone (optional)

1. Add your Apple ID in Xcode → Settings → Accounts.
2. In `ios/Config/Local.xcconfig`, set `DEVELOPMENT_TEAM` to your team ID and `BUNDLE_ID_PREFIX` to something unique to you (for example `com.yourname`).
3. Run `xcodegen generate` again, plug in the phone, pick it in the toolbar, and press ⌘R.
4. The first time, trust the developer on the phone: Settings → General → VPN & Device Management.

A Personal Team can sign a development build for a connected iPhone. TestFlight requires an [Apple Developer Program team](https://developer.apple.com/help/account/membership/programs-overview/). Before switching teams or replacing a development install, use **You → Settings → Save archive to Files** and check that the export finishes.

### Prepare a TestFlight build

1. Select the enrolled team in the local configuration. Use the bundle identifier registered for Lifeline.
2. Set `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `ios/project.yml`. Use an unused build number. Run `xcodegen generate` in `ios/`.
3. Choose the Lifeline scheme and a generic iOS device. Use **Product → Archive**. Release always uses real local storage. Scripted launch arguments work in Debug only.
4. In Organizer, check the app version, signing team and privacy report. Check both the first-party and dependency manifests. Validate the app before distribution.
5. For a first external beta, prepare the [TestFlight review information](https://developer.apple.com/help/app-store-connect/test-a-beta-version/invite-external-testers/). Recording and playback need no sign-in. AI suggestions are optional and use the tester's own Anthropic API key. Never put a key in the build or review notes.

## Status

V1 milestones M1–M8 have shipped: record, transcribe, extract and confirm, place, land, organize, steady, memory kinds and entities, and the spoken interviewer. Card follow-ups have shipped too.

The five-sections design (`docs/specs/2026-11-15-five-sections.md`) is in progress. The shell (five tabs and the record bar), the entity pages with the People grid, the You portrait and the Timeline spine (S6a) have shipped. Chapters (S6c) have shipped too: a chapter is a name with optional stated years, a moment's tag opens the chapter's sheet, and a life map shows every chapter. The pinned life strip (S6b) has shipped too: a card under the Timeline's title shows the whole life as a strip, a frame over the years on screen and a "During" line with the chapters for those years, and a tap on it opens the life map. `docs/plans/2026-11-15-sections.md` gives the ship order for the rest. Plans are in `docs/plans/`, specs in `docs/specs/`, and the decision log in `docs/DECISIONS.md`.

## Stack

iOS native (Swift/SwiftUI). The `ios/LifelineKit` Swift package holds the core logic and the `ios/Lifeline` app target holds the screens. The app uses the Anthropic API directly for optional memory suggestions. The web viewer is deferred to Phase 3. See `docs/DECISIONS.md`.

## Layout

- `ios/Lifeline/` — the app: screens (`Screens/`; the tabs and the record bar are in `Screens/Shell/`), wiring (`Dependencies.swift`).
- `ios/LifelineKit/` — the logic package and its tests (`Tests/LifelineKitTests/`).
- `ios/LifelineUITests/` — UI tests that drive the app in scripted mode.
- `ios/project.yml` — the XcodeGen source for the Xcode project.
- `docs/` — principles, overview, decisions, specs, plans, designs.

## Troubleshooting

- **"Config/Local.xcconfig" not found, or `xcodegen` fails.** Do step 2 of setup, then run `xcodegen generate`.
- **Xcode shows files in red, or a new screen is missing.** Someone changed `project.yml` or added files. Run `xcodegen generate` in `ios/` and reopen the project.
- **"No such module 'LifelineKit'" or package errors.** File → Packages → Reset Package Caches, then build again.
- **Strange kit-test crashes after switching branches.** Run `swift package clean` in `ios/LifelineKit`, then `swift test` again.
- **Known flaky tests.** These sometimes fail on a full run and pass when run alone. They are not caused by your change:
  - `SegmentPlayerTests.playStartsAtRangeStartAndStopsAtRangeEnd` (depends on the Mac's audio output)
  - `SessionRecorderTests.stopReturnsBeforeExtractionFinishes` (timing under load)
  - Some `BackupTests` (these write real files into `~/Documents`)
  - UI tests that time out while another build runs. Rerun the one test on a quiet Simulator.
  - `SteadyUITests.testStatusLineShowsWhileSortingAndGoes` (failed once on a whole-suite run and passed alone; the cause is not found)
