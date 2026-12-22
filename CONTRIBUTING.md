# Contributing to Microduck

Thank you for helping. This guide explains how to set up the project, how to test a change and what a good pull request contains.

Everyone who takes part agrees to follow the [Code of Conduct](CODE_OF_CONDUCT.md).

## Ways to help

- **Report a bug.** Open an issue with the bug report form. Say whether you used a real robot or the mock robot.
- **Translate a server message.** The robot's console answers in Chinese. When the app shows Chinese text, open an issue with the exact text, or add the translation yourself (see below).
- **Improve a screen or add a control.** For a larger change, open an issue first, so we can agree on the approach before you write the code.
- **Improve the documentation.** Corrections and clarifications are always welcome.

## Set up the project

You need:

- Xcode 26 or later.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen), only if you change `project.yml`: `brew install xcodegen`.
- [uv](https://docs.astral.sh/uv/), only for the mock robot: `brew install uv`.

Steps:

1. Fork the repository and clone your fork.
2. Open `Microduck.xcodeproj` in Xcode.
3. Run the **Microduck** scheme on an iPhone simulator. The simulator needs no signing setup.
4. To run on your iPhone, copy `Config/Signing.local.xcconfig.example` to `Config/Signing.local.xcconfig` and set your team ID and bundle ID prefix. Git ignores this file. Never commit a team ID or a bundle ID that belongs to you.

## Work without a robot

Start the mock robot in a terminal:

```sh
uv run --python 3.12 MockRobot/mock_robot.py --port 8091
```

Then connect the app to `127.0.0.1` in the simulator. The mock reproduces the console's checks and error texts. If you change how the app talks to the robot, update the mock in the same pull request, so the two stay in step.

## Project rules

### The Xcode project

`project.yml` is the source of the Xcode project. Do not edit `Microduck.xcodeproj` by hand. To add a file, a setting or a target:

1. Change `project.yml`, or add the file under the right folder.
2. Run `xcodegen generate`.
3. Commit both `project.yml` and the generated `Microduck.xcodeproj`.

The CI checks that the committed project matches `project.yml`.

### Code style

- Follow the style of the code around your change. The project uses Swift 6 with strict concurrency and `MainActor` as the default isolation.
- Use the Observation framework (`@Observable`) for state, and SwiftUI for views.
- Write a doc comment when the code follows a rule of the robot's protocol. State the rule and why the code needs it. For example: "The robot rejects `seq` unless it is an integer, so a whole number must not serialize as `12.0`."
- Keep user-visible text in English.

### Translations of server messages

`Microduck/Networking/ServerText.swift` maps the console's Chinese messages to English. Add new entries in the section for the source that sends them. Keys have no trailing `。` or `！`. A sentence in English ends with a period. A label does not.

## Test your change

Run the unit tests before you open a pull request. In Xcode, press <kbd>⌘</kbd><kbd>U</kbd> with the **Microduck** scheme. From a terminal:

```sh
xcodebuild test -project Microduck.xcodeproj -scheme Microduck \
  -destination 'platform=iOS Simulator,name=<your simulator>' CODE_SIGNING_ALLOWED=NO
```

Add a unit test in `MicroduckTests` when you change protocol code: encoding, parsing, sequencing or translation. A good test fails when the behavior breaks. It does not only check that the code runs.

For changes to screens, run the **MockTour** scheme with the mock robot running. The tour taps through every screen and saves screenshots to `/tmp/mdshots`. Attach before and after screenshots to your pull request.

## Open a pull request

1. Create a branch from `main`.
2. Keep the pull request to one topic. Split unrelated changes into separate pull requests.
3. Write a clear title and describe what changed, why, and how you tested it. The pull request template lists the questions.
4. Make sure the CI passes.

A maintainer reviews every pull request. We may ask for changes. That is a normal part of the review.

## License

By contributing, you agree that your contributions are licensed under the [MIT License](LICENSE) of this project.
