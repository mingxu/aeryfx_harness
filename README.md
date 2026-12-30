# Plugin Harness

Plugin Harness is a standalone testing tool used by [AeryFX](https://aeryfx.com),
which develops audio effects plug-ins for digital audio workstations (DAWs). The
macOS app loads AUv2 and VST3 in the same window. The Windows app loads VST3.

## Features

- **Plug-in hosting.** Discover installed effects, open their native editors, and restore the last selected effect and its saved state on macOS. For AUv2 effects without a native editor, macOS shows generic Audio Unit controls.
- **Audio audition and rendering.** Render mono or stereo WAVs, then listen to the dry and processed versions. The macOS AUv2 host also supports processed file loops, live input monitoring, and MIDI during playback. Offline sidechain WAVs are available for macOS AUv2 and Windows VST3 effects with a separate sidechain input.
- **Repeatable measurements.** Render from the command line or use macOS MCP to enumerate parameters, set values, and read them back. macOS offline renders report block timing, deadline misses, peak level, and nonfinite samples.
- **Editor automation and recording on macOS.** Use MCP to capture AUv2 and VST3 editors and send mouse or keyboard actions. On macOS 14 or later, record the visible editor and optional harness playback audio to MP4.

## User scenarios

### Evaluate an audio plug-in without a DAW

Select an installed effect and open its editor. Load a WAV, adjust the controls, and render it. Use **Play Dry** and **Play Processed** to hear what changed. For a macOS AUv2 effect, loop a section through the plug-in while turning controls to hear the changes as you make them.

### Test AUv2 and VST3 editors

Open both formats in the macOS app and start each check from the same preset, window size, and appearance. Use `ui_capture` to save the initial editor view and `ui_action` to exercise controls, menus, and keyboard shortcuts. Capture the result and read back any exposed parameter to check that the gesture had the intended effect. The Windows host supports manual VST3 editor checks.

### Run audio plug-in regression tests

Render the same WAV through a baseline build and a candidate build. Keep the sample rate, channel count, parameter values, block size, and tail length fixed. Use the command-line renderers for repeatable runs, then compare the output WAVs against your expected result. On macOS, use the reported block timings and deadline misses to spot performance regressions.

### Create a tutorial video

Open the plug-in and prepare the WAV and editor settings you want to demonstrate. On macOS 14 or later, use `start_recording` to capture the visible editor with optional playback audio. Demonstrate the controls while auditioning the example, then use `stop_recording` to save the MP4 for editing. For macOS VST3, render the processed example first so you can audition it during the recording.

## AeryFX plug-ins tested with the harness

AeryFX used Plugin Harness, MCP, and UI automation to exercise the native editors
and check parameter changes in these plug-ins.

- **BatFX** is a tempo-synced stereo delay with editable multitap echoes, vocal ducking, filters, and modulation. [BatFX](https://aeryfx.com/)
- **FlamingoFX** is a mastering plug-in with seven reorderable processors, including EQ, dynamics, stereo imaging, and limiting. It also provides loudness and peak metering. [FlamingoFX](https://aeryfx.com/products/flamingofx)
- **PloverFX** cleans up spoken and sung vocals with mouth de-click, de-plosive, voice de-noise, and spectral de-ess tools. [PloverFX](https://aeryfx.com/products/ploverfx)
- **WrenFX** builds up to eight harmony parts and 256 virtual singers from one vocal performance. [WrenFX](https://aeryfx.com/products/wrenfx)

## AeryFX Studio Guides

AeryFX makes its plug-in tutorials with native editor footage recorded in Plugin
Harness. MCP controls playback and reads back parameter changes, while UI
automation performs the gestures shown in the recordings.

- [AeryFX on YouTube](https://www.youtube.com/@AeryFX-k8d)
- [AeryFX on TikTok](https://www.tiktok.com/@aeryfxplugins)

## Build

Use CMake 3.21 or later and a Steinberg VST3 SDK checkout with its submodules
initialized. Build outside the source tree.

### macOS

```sh
cmake -S . -B "$HOME/sounds/plugin_harness/build-mac" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DVST3_SDK=/path/to/vst3sdk
cmake --build "$HOME/sounds/plugin_harness/build-mac"
open "$HOME/sounds/plugin_harness/build-mac/out/Audio Unit Harness.app"
```

The output directory also contains `au-render` for unattended AUv2 rendering.
Run it without arguments for usage. For unattended VST3 rendering, pass
`--offline-vst3` to the executable inside the app bundle.

MCP listens on loopback at port 8765 by default. Use `AU_HARNESS_MCP_PORT` to
select another port. The owner-only token file defaults to
`~/sounds/plugin_harness/harness-mcp.token` with the port appended to its base
name for nondefault ports. Recordings default to
`~/sounds/plugin_harness/harness-recordings`. Override the directories with
absolute paths in `PLUGIN_HARNESS_TOKEN_DIR` and `PLUGIN_HARNESS_RECORDING_DIR`.
Editor automation and capture need the corresponding macOS permissions and
the **Enable UI Automation** checkbox.

### Windows

```powershell
$build = "$env:USERPROFILE/sounds/plugin_harness/build-windows"
cmake -S . -B $build -A x64 "-DVST3_SDK=C:/path/to/vst3sdk"
cmake --build $build --config Release
& "$build/out/Release/AeryFXHarness.exe"
```

For unattended rendering, pass `--render <plugin.vst3> <input.wav> <output.wav>`.
