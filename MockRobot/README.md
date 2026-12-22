# Mock robot

A local stand-in for the phone console that runs on the robot (`zero_web.py`, port 8091), for testing the Microduck app without the robot.

```sh
uv run --python 3.12 MockRobot/mock_robot.py --port 8091
```

In the iOS Simulator, connect to `127.0.0.1`. On a phone, use this Mac's IP address. Names such as `mac.local` are refused with 403, as on the robot.

| Flag | Effect |
| --- | --- |
| `--port` | Port to listen on. Default: 8091. |
| `--no-keys` | Start without saved AI keys, to test the setup errors. |

## What it simulates

- **Session:** cookie, `Origin`, JSON and sequence checks, with the console's Chinese error texts. Restarting the mock expires every session.
- **Body:** Start homes the robot (about 1.5 s); Start again turns walking on or off. Select relaxes it. The sticks move a simulated pose, which is reported as `mock_pose` in the status; the real robot does not send that field.
- **Control:** input ownership with a 0.6 s lease, skills, expressions, volume, walk/roller switch (about 2 s), autonomous behaviors, pickup detection and face lights.
- **Shutdown:** the robot goes offline after about 2 s and boots again about 18 s later.
- **AI:** a scripted dialogue turn every few seconds, with microphone levels, reply audio (a tone), tool results and photos of the test picture. Nothing is sent to an AI service.
- **Camera:** WebRTC through the signalling WebSocket, 640x480 at 15 fps, showing a test pattern with a clock. It uses H.264 like the robot, or VP8 if the installed PyAV has no `libx264`.
