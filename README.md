# ecart

`ecart` is a VST® 3 stereo distortion and width effect. It derives a controlled
side signal by applying equal and opposite bias to two oversampled instances of
the same waveshaper. The output contains no intentional DC offset.

There is no custom editor. Hosts display the standard parameter view.

## Parameters

| Parameter | Range | Default | Description |
|---|---:|---:|---|
| Bypass | Off / On | Off | Click-smoothed, latency-compensated bypass |
| Drive | 0–30 dB | 6 dB | Gain before the paired waveshaper |
| Bias | 0–100% | 40% | Opposite transfer-curve offset |
| Width | 0–200% | 100% | Level of the generated side signal |
| Mix | 0–100% | 100% | Parallel mid distortion and generated side |
| Output | −18–+6 dB | −3 dB | Post-effect gain |
| Mode | Soft / Hard | Soft | Waveshaping curve |

Soft is `tanh`: the curve compresses towards its limit, so harmonics roll off
with order. Hard clips flat, which keeps a hard edge at any drive.

The original side signal is preserved. Generated side is fourth-order
high-pass filtered at 160 Hz so the effect does not widen bass fundamentals.

## Signal path

The mid signal is oversampled by a linear-phase Blackman-Harris FIR resampler.
Two matched branches of the selected curve receive opposite bias. Their sum
produces the distorted mid and their difference produces side. Static side at
zero input is cancelled analytically before downsampling; post-processing
removes residual DC.

Oversampling is 16x with 513 taps, cut for a 32-sample group delay. Dry mid and
side use that same delay, and the VST processor reports it to the host.

Changing mode crossfades over 20 ms. Both curves share the resampler, so the
crossfade happens before the decimator, where it is exact, and no filter state
is disturbed by the switch.

## Building

Zig 0.16.0 is required.

```sh
zig build
zig build test
zig build integration
zig build benchmark
zig build package
zig build quality
```

Bundles are staged under `zig-out/vst3/` for Windows x86_64, macOS arm64 and
x86_64, and Linux x86_64. macOS bundles are unsigned.

`zig build quality` is the release gate. It runs the unit, ABI integration,
numerical, and performance tests plus every cross-platform package build.

## License

The project is MIT licensed. VST 3 ABI declarations are derived from
Steinberg's BSD-licensed VST 3 C API. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

VST is a registered trademark of Steinberg Media Technologies GmbH.
