# OpenSkydive in Morning Mist

The macOS and Windows release scripts stage the [OpenSkydive native executor](https://github.com/Mars-CRM-Agent/OpenSkydive/tree/1da55129218f71dcfceec14a5306d041f60c6b07) and Node in the application. Building requires Git, npm, curl, tar and either Xcode or the Windows Rust toolchain used by bao_iroh. End users need none of these build tools. The pinned commit, Node checksums and license files are handled in [bundle_openskydive.dart](../bundle_openskydive.dart).

Enable Computer Use in General settings and select OpenSkydive. On macOS 14 or later, allow Accessibility and Screen Recording for Morning Mist. Some application-specific actions also use Apple Events. Existing CUA selections remain active. A change takes effect at the next idle turn in a supported local chat.

The bundle pins OpenSkydive 0.1.67. Each session gets its own native helper and uses the upstream desktop lock. The chat tools include `observe`, `act`, `list_apps`, `search_actions`, `get_action_guide` and `execute_action`. Check availability before use. Excel automation via AppleScript requires Excel on a Mac. Drawing, WeChat input and some Windows actions can take foreground focus.

When the local Morning Mist model proxy provides a vision route, chat also supports `locate_click`, `static_layout`, `wait.vision` and `until.vision`. Verify the result of a visual click. Without this route, use the accessibility tree or an observation with a screenshot and coordinates. A local proxy can forward images and text to the configured provider.

## Floating command bar (HUD)

For browser input, enable the target browser in **Settings → Browser → OpenSkydive browser control**. The switches start off, apply to chat and the native planner, and are checked again before input. Local MCP calls still require individual approval. The bundled OpenSkydive uses a private permission file. No browser extension is needed. For plain text clicks it can use its own web route when the target browser already exposes a local DevTools endpoint. Otherwise it uses the native executor, which may briefly focus the window on Windows. Verify the target page and the outcome before submitting more data.

Morning Mist does not import standalone OpenSkydive's high-risk app grants. Operations that require the standalone consent flow are refused in the bundled runtime.

Select a local project and use **Show bar** in General settings or press **Command+Shift+Space** on macOS or **Ctrl+Alt+Space** on Windows. Change the shortcut with `chat.openSkydiveHotkey`. Clearing it disables global activation.

Drag the grip or project title to move the bar. Releasing the mouse saves its position. Results open above the input if needed. The droplet adjusts transparency from 0% to 80%. General settings also control size (70–160%) and automatic result collapse (2–10 seconds or off). Hover to keep a result visible. Use Command or Ctrl with −, = or 0 to shrink, enlarge or reset.

Use the model menu on the bar to choose a mode.

- **Morning Mist** starts a separate project conversation with the Claude Code kernel. Follow-ups continue in the same chat. Open the result for history and approvals. Standard chat permissions apply.
- **OpenSkydive native planner** runs the upstream AgentRun loop. Pick an enabled model with image input and tool calling. Each desktop tool call requires approval in the bar. Text streams into the result and the history button shows the current task. A new task or changing modes clears this private thread. Standard models use the Morning Mist model proxy.
- **Gemini Live** requires an explicitly configured Google Gemini provider with a Live or native-audio model and its own Google API key. Selecting it and approving access lets the planner stream the target window to Google during the task. Google handles usage charges directly.

Press Enter to send or steer a running task. Escape hides the bar and leaves work running. Use Stop or **Ctrl+Option+Esc** on macOS (**Ctrl+Alt+Esc** on Windows) to interrupt the HUD task. The global stop shortcut is registered only during a run, subject to OS availability. Command+N or Ctrl+N starts a new task when idle.

The microphone inserts an editable draft using on-device recognition on supported Macs or Windows voice typing (Win+H). Grant microphone and speech recognition access when prompted. Review the draft before sending.

Optional instructions are stored locally and sent to the selected model at the start of native tasks. Remembering results is off by default. When enabled, the app keeps up to 600 characters from each of the last 20 successful results and includes up to three matching the project and model in new requests. Disabling this option clears the local result cache. The standalone app's provider settings, hosted memory, voice service, subscriptions and account sync are outside this integration.

## Local MCP service

Enable the local MCP service manually in General settings and copy the connection configuration into a trusted client. The configuration includes a secret bearer token. Starting the service generates a new token and port. It binds only to 127.0.0.1, refuses browser Origin requests and stops with the app. The endpoint accepts MCP POST requests, with a 1 MiB request limit. Discovery calls can read the catalog. Desktop operations, including observations, require approval in the HUD within 60 seconds. This service has no Morning Mist model credentials or vision route.

## Local debug build

After building Flutter, stage the engine before launching the app. On Apple silicon run

```sh
app="build/macos/Build/Products/Debug/Morning Mist.app"
dart run tool/bundle_openskydive.dart "$app" darwin-arm64
"$app/Contents/Helpers/openskydive-node" --no-addons "$app/Contents/Resources/openskydive/morning-mist.mjs" --check-native
```

For Intel use darwin-x86_64. On Windows pass the release directory containing the Flutter executable and its matching `vcruntime140.dll` and use windows-x64 or windows-arm64. The bundler copies this DLL beside the native helper. The diagnostic command on Windows is

```powershell
.\openskydive\node.exe --no-addons .\openskydive\morning-mist.mjs --check-native
```

The diagnostic checks helper identity and reports permissions for the invoking process. It does not capture a window or send input. Run it from a terminal only for diagnostics. The app's permission grants may differ.

## Integration checks

With a staged macOS debug bundle, run the Node checks and the Flutter proxy test from the repository root.

```sh
app="$PWD/build/macos/Build/Products/Debug/Morning Mist.app"
export MM_TEST_OSD_RUNTIME="$app/Contents/Resources/openskydive"
"$app/Contents/Helpers/openskydive-node" tool/openskydive/test-runtime.mjs "$MM_TEST_OSD_RUNTIME"
flutter test --no-pub test/cua
```

On Windows, point the checks at a staged bundle in a path containing spaces to exercise the same process launch as an installed desktop client. The Flutter test also checks the bundled DLL and starts the native helper for a health check.

```powershell
$env:MM_TEST_OSD_RUNTIME = "C:\Test Builds\Morning Mist\openskydive"
& "$env:MM_TEST_OSD_RUNTIME\node.exe" tool/openskydive/test-runtime.mjs "$env:MM_TEST_OSD_RUNTIME"
flutter test --no-pub test/cua
```

The checks above use loopback model fixtures and deny real desktop actions. They do not verify live provider entitlements, microphone access or real-window video.

For a live browser check, run `node tool/openskydive/test-browser.mjs "<staged runtime>" "<Chrome for Testing executable>"`. It starts an isolated profile without extensions and clicks a button on a loopback page. The test checks denial before authorization, one click after authorization, and denial after revoking that browser. On an isolated Windows desktop with no other Chrome windows, append `--native-windows` to exercise UI Automation without a DevTools port.
