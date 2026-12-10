# Guest helper

`TerminalMacGuest.app` is terminal-mac's helper from its 0.2.0 (6) release by Govijr (MIT, see ../LICENSE),
byte for byte. Inside the virtual Mac it can capture the screen and post input for the `sparehost` command.

It is kept as built and signed by its author on purpose: macOS ties the virtual Mac's Screen Recording and
Accessibility permissions to its signature, so a rebuilt helper would ask for them again. `build.sh` checks its
CDHash (`9b3b79e7826a26cc44fa230cccb34e7318a246ae`) and stops if it changed.
