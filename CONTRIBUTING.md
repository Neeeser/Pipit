# Contributing to Pipit

Pipit is a Swift package that builds a macOS menu-bar application and a browser
sensor. Contributions should keep capture reliable, meeting content private,
and stored recordings readable across versions.

## Requirements

- macOS 15 or later
- Swift 6
- Xcode 26 or later
- Node.js 22 for browser sensor changes

## Build and test

Clone the repository and run the application tests:

```sh
git clone https://github.com/Neeeser/Pipit.git
cd Pipit
./scripts/build.sh debug
./scripts/test.sh
```

Build an application bundle with:

```sh
./scripts/bundle-app.sh debug
open dist/Pipit.app
```

Use the scripts instead of bare SwiftPM commands. They configure the SDK and
repair known Command Line Tools problems before Swift runs. `scripts/test.sh`
runs `swift test --no-parallel`. Running `swift test --no-parallel` directly
works when the repairs are not needed. The suite shares temporary directories
and process-wide state, so it must not run in parallel.

Xcode runs suites in parallel by default. Give a suite `.serialized` when its
own tests collide with each other. One test in `CaptureEngineHardening` depends
on a real-time watchdog and needs the whole run serial, which is why
`scripts/test.sh` passes `--no-parallel`.

## Open in Xcode

```sh
open Pipit.xcodeproj
```

Run the `Pipit` scheme to launch the menu bar app. The test navigator lists the
package's `PipitTests` suite, subject to the parallel-run caveat above.

`project.yml` is the source for the project, and `xcodegen generate` rewrites
`Pipit.xcodeproj` from it. Edit `project.yml` and regenerate rather than
changing target settings in Xcode, because CI regenerates the project and fails
on a difference. Modules and tests stay in `Package.swift`, which the project
references as a local package. In a clone whose directory is not named `Pipit`,
`xcodegen generate` renames that package reference and changes two lines in
`Pipit.xcodeproj/project.pbxproj`, and those two lines must not be committed.

The Xcode build and `scripts/bundle-app.sh` read the same `App/Info.plist` and
`App/Pipit.entitlements`. Both stamp the version and the build number over what
that plist says, and [releasing](docs/RELEASING.md) explains where the two
numbers come from and why a local build made after the `v0.1.10` tag reads
`0.1.11-dev.<sha>`.

## Targeted checks

List or filter application tests with:

```sh
./scripts/test.sh --list
./scripts/test.sh --filter MicrophoneRecoveryCoordinatorTests
```

The filter matches the Swift type name of a suite or test, not the display
name in its `@Suite` or `@Test` label.

Suites that run the echo canceller or the full processing pipeline over seconds
of speech, draw whole windows only to check that they lay out, or score a whole
benchmark transcript carry the `.slow` tag, written as
`@Suite("Name", .tags(.slow))` on one line. They make up most of a full run.
`./scripts/test.sh --fast` runs every other test, and `./scripts/test.sh --slow`
runs only the tagged suites.
`scripts/slow-suites.sh` reads the tag from the sources, because SwiftPM cannot
select by tag, and fails when a `.slow` is not on a suite line it can read. Tag
a new suite when its tests take several seconds each.

Pull request CI runs one macOS 26 job: lint, the project file check, one debug
build and `./scripts/test.sh --fast`. The slow suites, the Xcode project build
and the release bundle run after merge, on the push to `main`, and a release
needs them to pass. CI builds the slow suites optimised (`PIPIT_OPTIMIZE=1`,
read by `scripts/spm-env.sh`). Every CI job runs on macOS 26; none runs on
macOS 15, so check a change that touches system APIs on a macOS 15 Mac. Run
`./scripts/test.sh --slow` locally before opening a pull request that changes
audio or processing code.

When CI fails on `main`, it opens an issue titled "CI is failing on main" and
closes it once `main` passes again.

Run the browser sensor tests after changing `extension/`:

```sh
cd extension
npm ci
npm run lint
npm test
npm run build
```

`npm run lint` is ESLint over `shared/` and `test/`, with the same flat config
CI runs.

To try the changed extension in Firefox, load it as a temporary add-on: open
`about:debugging#/runtime/this-firefox`, choose Load Temporary Add-on, and select
`extension/dist/firefox/manifest.json`. Firefox drops a temporary add-on when it
quits, so this repeats each launch. Pipit itself only offers the signed add-on a
release build carries, because release Firefox refuses an unsigned one; see
[releasing](docs/RELEASING.md) for how that gets signed.

Run the full application and extension tests before opening a pull request:

```sh
./scripts/test.sh
(cd extension && npm test)
```

Run `./scripts/test-update.sh` after changing the updater. It builds two
versions, serves a local appcast, and checks that the older copy updates itself.

Run `./scripts/check-offline.sh` after changing model installation or code that
constructs `PipitRuntime`, `SetupModel`, or `LocalModelManager`. It fails if an
ordinary test starts a model download.

## Project structure

`PipitCore` contains deterministic logic. The audio, detection, integration,
local AI, speaker, service, and UI modules own their corresponding I/O and state.
See [the architecture guide](docs/ARCHITECTURE.md) for module boundaries and
data flow.

The browser sensor lives in `extension/`. The `pipit-nativehost` executable
relays its events to Pipit.

## Pull requests

Keep each pull request focused on one change. Add a regression test for every
bug fix and confirm that the test fails before the fix and passes after it.
Test behavior at the lowest layer that exposes the defect.

GitHub fills the description from `.github/PULL_REQUEST_TEMPLATE.md`, which asks
for the problem, the change, and the testing. New issues use the bug and feature
templates under `.github/ISSUE_TEMPLATE/`. A user-visible change needs no
`CHANGELOG.md` entry, because the maintainer writes the notes when preparing a
release. Each release on the
[releases page](https://github.com/Neeeser/Pipit/releases) lists the merged pull
request titles and their authors, so write a title that says what changed.
Report a security problem privately instead, through the process in
[SECURITY.md](SECURITY.md).

Every pull request carries at least one of `breaking`, `feature`, `fix`, `docs`,
`ci`, `chore`, `dependencies`, or `skip-changelog`. GitHub groups the merged
pull request titles on a release by that label, so `breaking`, `feature`, and
`fix` become the headings a reader sees and the rest stay out of the list. A
fix for a change that has not been released yet takes `skip-changelog`, since
nobody using Pipit had the bug. The `PR labels` check fails until a label is
present, and its log names the labels it accepts. A maintainer adds the label if
you cannot.

Do not commit recordings, API keys, benchmark audio, or meeting content. The
CI hygiene job rejects audio files and strings shaped like API keys.

Ad-hoc application builds receive new macOS permission grants after each
rebuild. A Developer ID build keeps a stable signing identity.

## Benchmarks and releases

Changes to speech models, diarization, alignment, or transcript assembly may
require the benchmark gate. See [Benchmarks](Benchmarks/README.md).

Maintainers can find the release procedure in
[docs/RELEASING.md](docs/RELEASING.md).

## License

Contributions are licensed under the [MIT License](LICENSE).
