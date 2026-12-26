# swift-aec3

[![CI](https://github.com/PycKamil/swift-aec3/actions/workflows/ci.yml/badge.svg)](https://github.com/PycKamil/swift-aec3/actions/workflows/ci.yml)

WebRTC's acoustic echo canceller, AEC3, in plain Swift. It takes the sound a computer plays out of what its
microphone hears, so that an app can listen while a video runs or while it speaks itself.

- **Any microphone, any speakers.** You hand in both signals as samples; no audio session or device is involved.
- **No dependencies.** About 2,400 lines of Swift, and Accelerate.
- **Same output as the original port.** On Apple chips it matches the Rust version it was written after to the
  last bit, and CI checks that.
- **Fast.** A release build runs about 150 times as fast as the sound on a recent Mac, and does not allocate
  memory while it works.

## Install

macOS 14 or iOS 17, Swift 6.

```swift
dependencies: [
    .package(url: "https://github.com/PycKamil/swift-aec3", from: "0.1.0"),
],
targets: [
    .target(name: "YourApp", dependencies: [.product(name: "AEC3", package: "swift-aec3")]),
]
```

## Use

Live, one block of 64 samples (4 ms) at a time:

```swift
import AEC3

let canceller = EchoCanceller()
var subtracted = [Float](repeating: 0, count: EchoCanceller.blockLength)
var turnedDown = subtracted

// For every block:
canceller.process(microphone: microphone, played: played, subtracted: &subtracted, turnedDown: &turnedDown)
```

A whole recording at once:

```swift
let (subtracted, turnedDown) = EchoCanceller().process(microphone: recording, played: soundtrack)
```

Two sounds come out:

| | What it is | Good for |
|---|---|---|
| `subtracted` | the microphone without the echo the filter predicts; a voice stays whole, some echo stays too | speech recognition |
| `turnedDown` | the rest of the echo turned down as well, which also dampens a voice that speaks over it | calls, and deciding whether anyone speaks |

### What it expects

- **16 kHz mono**, `Float` samples between −1 and 1. Convert other rates first, for example with `AVAudioConverter`.
- **Both signals from about the same time.** It finds the delay by itself, up to about 600 ms, but the played
  sound must not come later than its echo.
- **Every block, also silent ones.** Gaps in what it hears make it learn the room worse.
- **One thread at a time.** Use one `EchoCanceller` per microphone.

The output comes 64 samples (`EchoCanceller.latency`) after the input. It needs a few seconds of played sound to
learn the room. `EchoCanceller(roomBlocks:)` sets how much echo the filters hold, in blocks of 4 ms: the default
30 covers 120 ms, and more takes longer to learn.

On a Mac, ScreenCaptureKit can tell you what the computer plays.

## Limits

One microphone, one played signal, 16 kHz, and WebRTC's default settings. Several channels, higher sample rates
and the other settings are left out, along with the code only they need. Loud music is harder than speech, and a
voice much quieter than the echo is lost.

## Tests

    swift test

needs nothing else. It runs 21 made-up signals (among them rooms, headphones, clipping, a delay that jumps and
clocks that drift apart) and compares the levels with stored ones from the Rust version. It also checks that the
echo goes and the voice stays, the latency, and that block by block gives the same as all at once.

    scripts/compare.sh [FOLDER…]

builds the Rust version (needs [Rust](https://rustup.rs)) and compares every sample, on the same signals and on
your own recordings. Before the first release this also ran on 116 recordings from a real room, 27 minutes in all,
without one different bit. They are not in this repository.

If you change the arithmetic: the order of the sums and the separate multiply and add steps are on purpose.
Another order rounds differently, and the comparison fails.

## Credits and license

The algorithm and its tuning are from [WebRTC](https://webrtc.org). This package was written after
[sonora](https://github.com/dignifiedquire/sonora) (`sonora-aec3` 0.3.0), a Rust port of it. It was made for
[Skyfall](https://github.com/PycKamil/skyfall). It is not affiliated with Google or the WebRTC project.

BSD-3-Clause, like WebRTC: see [LICENSE](LICENSE).
