<p align="center">
  <img src="docs/images/banner.png" alt="Microduck: the iOS controller for a little walking robot duck" width="100%">
</p>

<p align="center">
  <a href="https://github.com/H3xept/microduck_ios_controller/actions/workflows/ci.yml"><img src="https://github.com/H3xept/microduck_ios_controller/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-FFC72E.svg" alt="MIT license"></a>
  <img src="https://img.shields.io/badge/iOS-18%2B-1B1D26.svg?logo=apple" alt="iOS 18 or later">
  <img src="https://img.shields.io/badge/Swift-6-F05138.svg?logo=swift&logoColor=white" alt="Swift 6">
  <a href="CONTRIBUTING.md"><img src="https://img.shields.io/badge/PRs-welcome-34C759.svg" alt="Pull requests welcome"></a>
</p>

Microduck is a native iPhone app for a small walking robot duck. It drives the robot with two touch sticks, streams the head camera, plays tricks and expressions, starts autonomous behaviors, and talks to the robot's AI companion.

The app talks to the phone console that runs on the robot (`zero_web.py`, port 8091) over your local Wi-Fi. It does not need a cloud service or an account. The repository also contains a mock robot, so you can build and test every screen without the hardware.

<p align="center">
  <img src="docs/images/screenshots/drive.png" alt="Drive screen with live camera and two sticks" width="19%">
  <img src="docs/images/screenshots/actions.png" alt="Actions screen with tricks and expressions" width="19%">
  <img src="docs/images/screenshots/behaviors.png" alt="Behaviors screen" width="19%">
  <img src="docs/images/screenshots/ai.png" alt="AI companion conversation" width="19%">
  <img src="docs/images/screenshots/robot.png" alt="Robot health and settings" width="19%">
</p>

## Features

- **Drive:** Two touch sticks walk, strafe and turn the robot. A head mode moves the head instead. The app sends the same virtual-gamepad frames as the robot's web console.
- **Camera:** Live video from the head camera over WebRTC, peer to peer on your network, with a full-screen mode.
- **Actions:** Tricks such as kicks, rolls and "play dead", plus expressions with sound.
- **Behaviors:** Free explore, laser chase and person following, with pickup detection.
- **AI companion:** Voice conversation with the robot, live microphone levels, reply playback, tool results and "ask what it sees" photos.
- **Robot:** Battery, CPU and servo health, walk or roller mode, speaker volume, face lights and shutdown.
- **Discovery:** Finds robots over Bluetooth, which advertise their IP address.
- **English everywhere:** The robot's console answers in Chinese. The app translates every known server message to English.

## Requirements

| Item | Version |
| --- | --- |
| Xcode | 26 or later (Swift 6.2 toolchain) |
| iOS | 18.0 or later, iPhone |
| Robot | Phone console `zero_web.py` on port 8091, on the same Wi-Fi network as the phone |
| Mock robot (optional) | [uv](https://docs.astral.sh/uv/) and Python 3.12 |

## Getting started

1. Clone the repository and open the project:

   ```sh
   git clone https://github.com/H3xept/microduck_ios_controller.git
   cd microduck_ios_controller
   open Microduck.xcodeproj
   ```

2. Select the **Microduck** scheme and an iPhone simulator, then press <kbd>⌘</kbd><kbd>R</kbd>. The simulator needs no signing setup.

3. To run on your own iPhone, set your Apple team once:

   ```sh
   cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig
   ```

   Then edit `Config/Signing.local.xcconfig`. Set `DEVELOPMENT_TEAM` to your team ID and `BUNDLE_ID_PREFIX` to a reverse-DNS prefix that you own, for example `com.yourname`. Git ignores this file.

4. In the app, enter the robot's numeric IP address, or tap **Find robot over Bluetooth**. The robot's console refuses host names such as `duck.local`.

## Try it without a robot

The mock robot simulates the console: session checks, walking, skills, behaviors, the AI dialogue and a WebRTC test-pattern camera.

```sh
uv run --python 3.12 MockRobot/mock_robot.py --port 8091
```

In the simulator, connect to `127.0.0.1`. On a phone, use your Mac's IP address. See [MockRobot/README.md](MockRobot/README.md) for the options and for what the mock simulates.

## How it works

```mermaid
flowchart LR
    subgraph Phone["iPhone: Microduck app"]
        Store["RobotStore / AIStore"]
        Cam["CameraSession"]
        Finder["RobotFinder"]
    end
    subgraph Robot["Robot"]
        Console["zero_web.py :8091"]
        Media["mediad (camera)"]
    end
    Finder -. "Bluetooth LE: IP in advertisement" .-> Robot
    Store -- "HTTP JSON: /api/mobile/*, /api/ai/*" --> Console
    Console -- "Server-sent events: status, AI stream" --> Store
    Cam -- "WebSocket signalling" --> Console
    Media -- "WebRTC video, LAN only" --> Cam
```

- `GET /api/mobile/hello` opens a session. The console sets a session cookie and accepts only the robot's numeric IP as the `Host` header.
- Every control command carries a monotonically increasing `seq`. The console drops a command whose `seq` is not above the last one it accepted.
- The sticks follow the robot's "web pad" protocol: while a stick is off centre, the app sends a `webpad_state` frame every 100 ms. One neutral frame ends the input.

The doc comments in `Microduck/Networking` and `Microduck/Stores` describe each part of the protocol in detail.

## Project layout

```text
Microduck/
  App/          App entry point and tab layout
  Camera/       WebRTC camera session
  Control/      Virtual gamepad
  Models/       Robot status and skill catalog
  Networking/   HTTP client, event stream, Bluetooth finder, server text translation
  Stores/       Observable state for the robot and the AI companion
  Views/        SwiftUI screens and shared components
MicroduckTests/     Unit tests (Swift Testing)
MicroduckUITests/   Screenshot tour against the mock robot
MockRobot/          Python stand-in for the robot's console
Config/             Signing settings
project.yml         XcodeGen spec, the source of Microduck.xcodeproj
```

## Contributing

Contributions are welcome: bug reports, translations of new server messages, new controls and documentation. Read [CONTRIBUTING.md](CONTRIBUTING.md) before you open a pull request. Everyone who takes part agrees to follow the [Code of Conduct](CODE_OF_CONDUCT.md).

To report a security problem, follow [SECURITY.md](SECURITY.md). Do not open a public issue for it.

## License

Microduck is available under the [MIT License](LICENSE). The duck artwork in `docs/images` and the app icon are original work under the same license.

Microduck is an independent community project. It is not affiliated with or endorsed by the makers of the robot hardware or its firmware.
