# Security policy

## Supported versions

Security fixes go to the `main` branch. There are no maintained release branches.

## Report a vulnerability

Do not open a public issue for a security problem.

Report it privately in one of these ways:

1. Use [GitHub private vulnerability reporting](https://github.com/H3xept/microduck_ios_controller/security/advisories/new).
2. Send an email to <me.leonardocascianelli@gmail.com>.

Include the steps to reproduce the problem, the affected code and the impact that you expect. You get a reply within seven days. When a fix is ready, we publish an advisory and credit you, unless you ask us not to.

## Scope

This policy covers the code in this repository: the iOS app and the mock robot.

The robot's own software, such as the phone console `zero_web.py` and its firmware, is not part of this repository. Report problems in that software to its makers.

## Known limitations

These properties come from the robot's console. They are not bugs in the app:

- The console serves plain HTTP on the local network, so the app allows insecure HTTP loads (`NSAllowsArbitraryLoads`). Anyone on the same network can read the traffic between the phone and the robot.
- The AI setup screen sends the speech and vision API keys to the robot over that same connection. Configure the keys only on a network that you trust.
