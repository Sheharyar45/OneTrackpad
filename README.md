# OneTrackpad

**One trackpad and keyboard for two Macs, even when they use different Apple Accounts.**

Push your pointer past the edge of one Mac's screen and it appears on the other. Push back and it returns. Your keyboard follows the pointer.

<p align="center">
  <a href="docs/demo.mp4"><img src="docs/demo.webp" width="360" alt="The pointer moves off one MacBook's screen and onto a second MacBook. Typing on the first one then adds text to a document on the second."></a>
  <br>
  <sub>The hand stays on the first Mac. The pointer and the typing show up on the second.</sub>
</p>

macOS has a built-in version of this called Universal Control, but it only works when both Macs are signed in to the same Apple Account. OneTrackpad is for everyone else: a work Mac beside a personal one, or two people sharing a desk. It is a small menu bar app that connects the Macs directly over your local network, with no account, server or extra hardware.

## Features

- **Cross at the edge.** Put the other Mac on the left, right, above or below. The pointer enters at the matching height.
- **Click, drag and scroll.** Smooth trackpad scrolling, double-clicks and dragging all work on the other Mac.
- **Keyboard follows the pointer.** You can turn this off in the menu.
- **Encrypted and paired.** Macs connect only with a matching pairing code.
- **Finds the other Mac by itself.** There are no IP addresses to type in.
- **Smooth on bad Wi-Fi.** A lost packet never freezes the pointer. See [the measurements](#why-udp).
- **Recovers safely.** If the connection drops, held keys and buttons are released and your pointer comes back.

## Install

You need two Macs on macOS 13 or later, on the same network. Run the same version on both.

Download `OneTrackpad.zip`, unzip it and move the app to Applications. Or [build it yourself](#build-from-source).

| Version | What it is |
|---|---|
| [**1.2**](https://github.com/Sheharyar45/OneTrackpad/releases/tag/v1.2) | Stable. Uses the older TCP connection. |
| [**2.0 beta**](https://github.com/Sheharyar45/OneTrackpad/releases/tag/v2.0-beta.1) | The Rust UDP transport described on this page. Passes its tests, but has had little real-world use so far. |

> [!NOTE]
> The app is not notarized by Apple, so macOS will probably block it the first time. Go to **System Settings → Privacy & Security** and click **Open Anyway**.

### 1. On the Mac you want to control

1. Open OneTrackpad and choose **Is Controlled**.
2. Allow **Accessibility**, and **Local Network** if asked.
3. Keep the pairing code it shows handy.

### 2. On the Mac with the trackpad

1. Open OneTrackpad and choose **Has the Trackpad**.
2. Allow the same permissions.
3. Enter the pairing code.
4. Click the menu bar icon and use **Other Mac Is On The** to pick the side it sits on.

## Use

| To do this | Do this |
|---|---|
| Go to the other Mac | Push the pointer against the edge you picked |
| Come back | Push back through the same edge |
| Switch from anywhere | Press <kbd>⌃</kbd> <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>K</kbd> |
| Start it automatically | Menu bar icon → **Open at Login** |

If the pointer ever seems stuck, <kbd>⌃</kbd> <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>K</kbd> brings it back.

## How it works

```mermaid
flowchart LR
  subgraph A["Mac with the trackpad"]
    T[Trackpad and keyboard] --> C["Event tap<br/>captures input"]
  end
  subgraph B["Controlled Mac"]
    R["Receiver<br/>tracks pointer and held keys"] --> I["Posts events<br/>into macOS"]
  end
  C -- "movement, clicks, scrolling, keys<br/>(encrypted)" --> R
  R -- "pointer left through the edge" --> C
```

1. The trackpad Mac watches for a short, deliberate push against the chosen edge, so brushing it does nothing.
2. It then holds back input from its own apps and sends it to the other Mac. Pointer movement is sent as distances rather than screen positions, so the two screens can be different sizes.
3. The controlled Mac moves its own pointer and replays the input. When the pointer is pushed back through the edge it came from, it hands control back.
4. If the other Mac goes quiet, control returns to the trackpad Mac in about 1.5 seconds.

### Why UDP

Up to version 1.2 the Macs talked over TCP, which delivers everything in order. When Wi-Fi lost a packet, all later movement waited for it to be resent and the pointer froze for up to a quarter of a second.

The transport is now a small protocol over UDP, written in Rust. Its one rule is that **every packet carries everything the other side has not confirmed yet**:

- Movement is sent as a running total, so the next packet makes up for a lost one.
- Clicks, keys and scrolling are repeated until confirmed. Each is tied to the movement total at which it happened, so a click lands where it was made.
- Any packet that arrives brings the other Mac fully up to date, so older ones are simply dropped. That also rules out replayed packets.

Measured with 60 seconds of movement at 120 per second, over a link with 4 ms delay each way:

| Packet loss | Worst lag, TCP | Worst lag, UDP | Slowest 1%, TCP | Slowest 1%, UDP | Freezes over 50 ms, TCP | Freezes, UDP |
|---|---|---|---|---|---|---|
| 0% | 13 ms | 14 ms | 5.5 ms | 5.3 ms | 0 | 0 |
| 1% | 23 ms | 22 ms | 14 ms | 12 ms | 0 | 0 |
| 2% | 253 ms | 21 ms | 103 ms | 13 ms | 4 | 0 |
| 5% | 261 ms | 30 ms | 228 ms | 13 ms | 21 | 0 |

This is one run on one Mac with macOS emulating the loss, made just before the transport was built into the app, so expect some variation. An earlier TCP run froze once at 1% loss. On a good network the two feel the same. The raw results are in `Bench/results`, and `Bench/run.sh` repeats the test.

## Tech used

The app is **Swift** on Apple's own frameworks. The transport is **Rust**, linked in as a static library.

| Technology | What it does here |
|---|---|
| **Core Graphics** (Quartz Event Services) | Captures input with a `CGEventTap` and replays it with `CGEvent` |
| **Rust** | The transport: packet format, resending, connection state and input checks |
| **Noise protocol** ([`snow`](https://github.com/mcginty/snow)) | Encrypts input and checks both Macs know the pairing code |
| **Network.framework** | Sends and receives the UDP packets |
| **Bonjour** | Finds the other Mac on the local network |
| **AppKit** | The menu bar app and its windows |
| **IOKit** | Keeps both displays awake while you work across them |
| **ServiceManagement** | Open at Login |
| **Bash, `swiftc`, `lipo`, `codesign`** | Builds one app for Apple Silicon and Intel, without Xcode |

### Code layout

| File | Contents |
|---|---|
| `Sources/Controller.swift` | The trackpad Mac: event tap, switching, connection |
| `Sources/Receiver.swift` | The controlled Mac: listener and input replay |
| `Sources/Wire.swift` | Messages, pairing code, and the bridge to the Rust core |
| `core/src/endpoint.rs` | The transport as a state machine, with no I/O or clock of its own |
| `core/src/packet.rs`, `input.rs` | Packet and input event layouts |
| `core/src/ffi.rs` | C interface used by Swift |
| `core/tests/` | The transport on a simulated network that loses, delays, reorders, repeats and corrupts packets |
| `Bench/` | Measures input delay under real packet loss |
| `Sources/Geometry.swift` | Screen edges, multiple displays, click counting |
| `Sources/App.swift` | Menu bar, settings, setup windows |
| `Tests/main.swift` | Tests, with real encrypted connections and a fake pointer |

## Build from source

You need Apple's Command Line Tools (`xcode-select --install`), not the full Xcode, and [Rust](https://rustup.rs) with both Mac targets:

```bash
rustup target add aarch64-apple-darwin x86_64-apple-darwin
```

```bash
git clone https://github.com/Sheharyar45/OneTrackpad.git
cd OneTrackpad
./build.sh        # creates build/OneTrackpad.app and build/OneTrackpad.zip
./build.sh test   # runs the tests, without touching your real pointer
./build.sh bench && sudo Bench/run.sh   # measures delay under packet loss
```

After you rebuild, macOS treats the app as new. Remove the old OneTrackpad entry from **Accessibility** settings and allow the new one.

## Security

An app that can type on your Mac deserves care, so here is exactly what it does:

- Input travels directly between the two Macs. Nothing goes to the internet.
- The pairing code carries 80 random bits, and both Macs must prove they know it. A Mac without the code cannot connect.
- Each connection uses fresh keys, so traffic recorded today stays private even if the code leaks later.
- The encryption comes from an established library, but the protocol around it is my own and has not been independently reviewed.
- The code is stored in `~/Library/Application Support/OneTrackpad`, in a file only your user can read. **Treat it like a password:** anyone on your network who has it can control that Mac. **Make New Pairing Code** replaces it.
- The trackpad Mac logs the length, distances and timing of each visit. It never logs keys or clicks.

## Limits

- Pinch, rotate, and three- or four-finger swipes are not sent across.
- Brightness, volume and media keys stay on the trackpad Mac.
- Unlock the controlled Mac with its own keyboard or Touch ID first.
- While a password field is active on the trackpad Mac, macOS stops its keyboard from being forwarded.
- The clipboard and files are not shared.
- It is a young project, developed on macOS 15 and used so far on one pair of Macs.

## Troubleshooting

The first line of the menu shows the current status.

| What you see | What to try |
|---|---|
| **Looking for the other Mac…** | Check both Macs run the same version; 2.0 cannot talk to 1.x. Check they are on the same network. Some office, campus and guest Wi-Fi stops devices from seeing each other; try another network or a USB-C or Thunderbolt cable between the Macs. |
| **Can't connect – check the pairing code** | Enter the code again from **Show Pairing Code…** on the other Mac. |
| **Needs Accessibility permission**, though it is on | Remove OneTrackpad from the Accessibility list, then allow it again. |
| The pointer is jumpy | Look at `~/Library/Logs/OneTrackpad.log` on the trackpad Mac. It records how each visit ended and the longest network gap. |

Found a bug? [Open an issue](https://github.com/Sheharyar45/OneTrackpad/issues) with your macOS versions and the relevant log lines.

## License

[MIT](LICENSE)
