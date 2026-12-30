# Plugin Harness

A standalone host for testing audio effects. The macOS app loads AUv2 and VST3
in the same window. The Windows app loads VST3.

- Open native editors, inspect parameters, and render WAVs with block timing.
- On macOS, use local MCP to select effects, read and write parameters, render
  files, and automate or record the editor. AUv2 also supports processed loops,
  input monitoring, MIDI, and offline sidechain WAVs.
- On Windows, audition dry and rendered audio and supply an offline sidechain
  WAV when the effect exposes a sidechain.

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
