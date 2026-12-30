# Nearside

A game streaming app for iPhone that connects to your own PC running Sunshine, Apollo or Vibepollo. It is built for playing with a controller, especially away from home.

**Status:** early development. There is nothing to install yet.

## What it aims to do better

- Adjust picture quality to the connection by itself.
- Reconnect by itself when the phone moves between Wi-Fi and mobile data.
- Stay small enough that one person can read all of the code.

## Measurements

Claims about speed are backed by tests in [bench](bench), which anyone can rerun.

| Test | What it measures | Runs on |
| --- | --- | --- |
| `connect-times.awk` | How long past streams took to start, and how much of that was the PC | The PC, using the streaming host's log |
| `encode-time.sh` | Time for the graphics card to compress one frame | The PC, using ffmpeg |
| `apple-decode.swift` | Time for Apple's decoder to unpack one frame | A Mac |

## Licence

GPL-3.0, see [LICENSE](LICENSE). The connection to the PC uses [moonlight-common-c](https://github.com/moonlight-stream/moonlight-common-c), which has the same licence. Nearside is not affiliated with Moonlight, Sunshine or VoidLink.
