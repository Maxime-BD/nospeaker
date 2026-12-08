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
  --voices <n>       melody notes per frame, 1–4 (default 2)
  --rate <hz>        haptic frames per second, 40–140 (default 95)
  --bass <x>         bass emphasis (default 1.2)
  --mid <x>          mid emphasis (default 0.9)
  --high <x>         high emphasis (default 0.55)
  --clarity <x>      tonal strictness, 0–1 (default 0.6; higher = cleaner, drops more noise)
  --external         play through an external Magic Trackpad, not the built-in one
  --quiet            no status line
  --help
```

Start with defaults; if nothing is felt, raise `--gain` or `--bass`. If it sounds buzzy on dense
music, raise `--clarity`; if too much of the mix disappears, lower it. `--rate` trades CPU for
smoothness (95 Hz is a good default). While it runs, a status line shows a level bar and the notes
currently being played.

`--demo` synthesizes a short song and writes it into BlackHole itself, so you can test the whole
chain — capture, analysis, haptics — without opening another app. It loops until Ctrl-C.

## how it works

- **Capture** — Core Audio `AudioDeviceCreateIOProcIDWithBlock` reads the loopback device. The audio
  thread only downmixes the first two channels to mono and pushes samples into a lock-free-ish ring
  buffer (a `trylock`, so a busy reader drops a block instead of stalling the audio thread).
- **Analysis** — a separate thread runs a 2048-point Hann-windowed FFT (Accelerate `vDSP`) over the
  last frame. Spectral flatness separates tonal frames from noise, so cymbals, breath and distorted
  guitars don't get amplified into a buzz; `--clarity` moves that cutoff. Peak picking then finds one
  bass voice (55–240 Hz) and up to `--voices` melody notes (250–3800 Hz), preferring simple intervals
  (octave, fifth, third) and dropping partials that are just harmonics of the bass. Pitches glide at
  most ~6% per frame instead of jumping, so a moving melody swoops rather than clicking. On noisy
  frames fewer (or no) melody notes are played; a jump in low-frequency energy marks a kick. The
  overall level is mapped *relative to a slowly decaying recent peak*, because loopback levels vary
  hugely between devices (a 64-channel BlackHole can be 40 dB quieter than a 2-channel one).
  A square-root mix keeps the melody audible under a loud bass instead of leaving only a thump.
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
