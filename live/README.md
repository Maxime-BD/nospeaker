# live mode: BlackHole → trackpad

`trackpad-music` turns the trackpad into a speaker for whatever is playing on your Mac.

It listens to a loopback device (BlackHole), follows the music with a fast analysis of the spectrum,
and drives the Force Touch trackpad's haptic motor with the bass, the melody and the transients. You
don't hear the song through the speakers; you feel and faintly hear it through the glass.

This is the `live/` companion to [nospeaker](../README.md). nospeaker speaks a fixed text; this
listens to a live stream.

```text
  Apple Music ─▶ BlackHole ─▶ trackpad-music ─▶ haptic motor
                    │
                    └─▶ (optional) Multi-Output Device ─▶ speakers
```

## before you start

- A Mac with a Force Touch trackpad (MacBook 2015+, or a Magic Trackpad 2+).
- [BlackHole](https://existential.audio/blackhole/): `brew install blackhole-2ch`, or install the
  2ch/16ch/64ch installer. Any of them works; the tool picks the first device whose name contains
  "BlackHole".
- Xcode or the Command Line Tools: `xcode-select --install`.

The motor is quiet and directional. Put the laptop on a hard table, take your hands off the glass,
and bring your ear close. On your lap it's much harder to hear.

## build

```sh
cd live
./build.sh
```

`build.sh` compiles `trackpadmusic.swift` for this Mac, ad-hoc signs it, and leaves the binary at
`live/trackpad-music`. To also copy it onto your `PATH`:

```sh
./install.sh        # installs to ~/.local/bin/trackpad-music
```

## route audio into it

1. In the app you want to hear (Apple Music, Spotify, a browser…), set the output to **BlackHole**.
2. Or, to keep hearing the song on the speakers *and* feed the trackpad, build a **Multi-Output
   Device** in *Audio MIDI Setup* that contains both your speakers and BlackHole, and pick that as
   the app's (or the system's) output.
3. Start the tool and play something.

```sh
trackpad-music
```

Nothing is sent to the speakers by the tool. It only reads BlackHole and drives the motor.

MacOS may ask for microphone access the first time: a loopback device is an input, so allow it in
*System Settings → Privacy & Security → Microphone*.

## options

```text
trackpad-music [options]

  --device <name>    listen to the audio device whose name contains <name>
                     (default: the first BlackHole device)
  --list             list audio devices and trackpads, then exit
  --demo             play a short test song through BlackHole (loops until Ctrl-C)
  --gain <x>         input gain before the haptic mapping (default 1.0, try 0.5–2)
  --voices <n>       melody tones per frame, 1–5 (default 3)
  --rate <hz>        haptic frames per second, 40–140 (default 95)
  --bass <x>         bass emphasis (default 1.2)
  --mid <x>          mid emphasis (default 0.9)
  --high <x>         high emphasis (default 0.55)
  --external         play through an external Magic Trackpad, not the built-in one
  --quiet            no status line
  --help
```

Start with defaults; if nothing is felt, raise `--gain` or `--bass`. `--rate` trades CPU for
smoothness (95 Hz is a good default). While it runs, a status line shows a level bar and the tones
currently being played.

`--demo` synthesizes a short song and writes it into BlackHole itself, so you can test the whole
chain — capture, analysis, haptics — without opening another app. It loops until Ctrl-C.

## how it works

- **Capture** — Core Audio `AudioDeviceCreateIOProcIDWithBlock` reads the loopback device. The audio
  thread only downmixes the first two channels to mono and pushes samples into a lock-free-ish ring
  buffer (a `trylock`, so a busy reader drops a block instead of stalling the audio thread).
- **Analysis** — a separate thread runs a 2048-point Hann-windowed FFT (Accelerate `vDSP`) over the
  last frame. Peak picking finds one bass voice (65–260 Hz) and up to four melody voices
  (260–3800 Hz), keeping frequencies stable between frames so tones don't click. A jump in
  low-frequency energy marks a kick. The overall level is mapped *relative to a slowly decaying
  recent peak*, because loopback levels vary hugely between devices (a 64-channel BlackHole can be
  40 dB quieter than a 2-channel one).
- **Haptics** — each frame becomes one `MTActuationCreateFromDictionary` call mixing the tones as
  sine `Tones`, played with `MTActuationActuate` at a safe level. This is the same private
  `MultitouchSupport` path nospeaker uses.

## caveats

- `MultitouchSupport` is private and undocumented; a macOS update can break it. The motor is never
  driven past its normal maximum.
- Loopback audio is captured locally and never leaves the Mac.
- It's a haptic remix, not hi-fi: it follows the bass, the melody and transients, not the full mix.
  Dense music is harder to follow than a clear melody and a steady beat.

## credits

Haptic driving pattern adapted from [nospeaker](https://github.com/os6/nospeaker) by
[Cody Collier](https://x.com/codycollier), MIT licensed. The capture and analysis code is new.
See the repository [LICENSE](../LICENSE).
