# Porting the Godot/.NET remake (植物大战僵尸杂交重制版) to macOS

The 杂交重制版 is a complete remake of the game in Godot with C# (0.30 to 0.34: Godot 4.7 and .NET 9; 0.35: Godot 4.8 and
.NET 10). The engine is already cross-platform, so the job is to swap the Windows engine and runtime for the official macOS
ones and keep the game's own pack and code. Reference: `build_hybrid_app.sh`.

**Triage.**
- Signs of such a build: a `*.pck` starting with `GDPC` (pack format, Godot version), a `data_<Assembly>_windows_x86_64/`
  folder (GodotSharp.dll, coreclr.dll), and an exe that contains `4.x.stable.mono.official`.
- Read the pack header: the flags bit 0 means the directory is encrypted, and each entry has its own flag (bit 0 =
  encrypted).
  - An encrypted pack needs the game's key; this project does not handle encrypted packs.
  - An unencrypted pack is reused as is.
- Read `project.binary` in the pack (ECFG key/value file) for the name, renderer, window size, stretch mode, max_fps,
  icon and `dotnet/project/assembly_name`.
- Scan the C# assembly for Windows-only APIs:
  - ASCII strings for P/Invoke DLL names;
  - UTF-16 user strings for `HKEY`, `C:`, `cmd.exe` and backslash paths.
  - Treat launchers (`*.hta`, `*.bat`) as plain text and never run them.

**Downloads.** Verify every download.
- Godot `Godot_v<ver>-stable_mono_export_templates.tpz` from godotengine/godot-builds; check it against SHA512-SUMS.txt.
  Only `templates/macos.zip` is needed.
- The `dotnet-runtime-<version>-osx-arm64.tar.gz` of the game's .NET (`runtimeconfig.json`: 9.0 or 10.0, any patch version)
  from builds.dotnet.microsoft.com; check its SHA-512 in the release metadata.
- crossgen2 of the same version (NuGet `microsoft.netcore.app.crossgen2.osx-arm64`, 11 MB); its SHA-512 is the `packageHash`
  of the package's catalog entry.

**Assembly** (`build_hybrid_app.sh`).
- Take the arm64 release binary of the template (from 4.8 on a file of its own, before part of a universal one) and rename it.
  The pack becomes `Contents/Resources/<binary>.pck`.
- Create `Contents/Resources/data_<Assembly>_macos_arm64/` and fill it:
  - the osx-arm64 runtime (`shared/Microsoft.NETCore.App/<ver>/*` and `host/fxr/<ver>/libhostfxr.dylib`);
  - the game's managed assemblies, satellite resource folders and runtimeconfig. Leave out every Windows-native file and
    every win-x64 framework assembly.
- Fill the template's Info.plist `$placeholders`, build the icon from the pack's `icon.png`, and sign ad hoc.

**Bugs met when moving a Godot .NET game from Windows to Apple Silicon.**

| Symptom | Cause | Fix |
|---|---|---|
| Mac tools cannot unzip the archive ("Unsupported ZIP compression method 9") | Windows zipped it with Deflate64 | `tools/deflate64/` (inflate64.c and unzip64.py: GBK names, CRC check) |
| `.NET: Failed to get GodotPlugins initialization function pointer`; a probe shows rc 0x80132006 | The win-x64 publish marked the game assembly x64-only (PE32+, Machine AMD64, IL-only); the arm64 binder rejects it | Set the COFF Machine field to ARM64 (0xAA64) when the image is IL-only, not ReadyToRun |
| The assemblies are several times larger than before and the arm64 runtime refuses them | Published with ReadyToRun: beside the IL there is x64 machine code. Changing header fields is not enough (exception directory, relocations, writable section) | `strip_r2r.py` copies IL, metadata, resources and field data into a plain ARM64 assembly. Patch the IL after that, then compile everything with crossgen2 (`--targetos osx --targetarch arm64 -O`, 8 s): the Mac app then has what the Windows version has |
| Component load problems without a manifest | Without deps.json the isolated load context receives every DLL in the folder, framework ones included | Retarget `<Assembly>.deps.json` to `osx-arm64` and list the macOS runtime pack |
| Same error with no host-side message | `COREHOST_TRACE` shows nothing | Probe with a 30-line C host: `hostfxr_initialize_for_dotnet_command_line`, then `load_assembly_and_get_function_pointer("GodotPlugins.Game.Main, <Assembly>", "InitializeFromGameProject", UNMANAGEDCALLERSONLY)`; print the rc |

**More macOS problems and their fixes** (found from 0.31 to 0.35; all live in `hybrid_mac/` and are applied by the build
script):

| Symptom | Cause | Fix |
|---|---|---|
| Characters lose parts: the normal zombie's tie and outer arm, the nut body under the flame, and others | The character shader (`AdobeAnimateManagedMultiMesh.gdshader`) decodes per-layer visibility bits with float maths (`mod(floor(mask / pow(2, bit)), 2)`). Apple GPUs compute it wrongly under Metal, MoltenVK and OpenGL alike | Rewrite the two mask functions with integer shifts and AND (`shader_intmask.py`, guarded by the original shader's md5) and write a patched copy of the pck with `pck_patch.py` |
| Buttons silent (mode stones, back arrows, every NinePatch button) | Data gaps that exist on Windows too: no `AudioPlay` in those handlers, and the default `ButtonClickPress` key is missing from AudioResource.json | GDScript autoload `ui_sfx_patch.gd` that hooks those buttons to the game's own `ButtonPress` / `GraveButtonPress` (identical to the original buttonclick/gravebutton) and skips buttons that already play a sound |
| No plant name when hovering a seed packet | Not implemented in the remake on any platform (0.31 to 0.35) | Autoload `packet_name_tooltip.gd` that reads the packet's `config.name` through `tr()` |
| Choppy animation | The game's own option 选项 > 动画帧率 (config `AnimeFrameRate`, default 30) overwrites `max_fps`; with vsync off, frame pacing drifts | Ship `vsync_mode=1`; tell the user to set 动画帧率 to the display's rate (60 in 0.31, 120 in 0.34; game speed does not change) |
| A loose override.cfg in Contents/MacOS breaks `codesign --strict` | Unsigned loose file | Put `res://override.cfg` inside the patched pck instead (the engine honours it) |
| Windowed resize changes the ratio | Godot has no aspect lock | Launcher (`launcher.c`) execs the engine with `DYLD_INSERT_LIBRARIES=libPvzHybridMac.dylib` (the template is ad-hoc signed, not hardened). The dylib hooks GodotWindowDelegate: any whole height, width = ratio rounded up (a width that is a fraction too small leaves a black line). Take the dragged side, or for a corner the nearest point on the diagonal, from the size AppKit proposes. Do not set `contentAspectRatio` as well: AppKit then ignores some drags |
| Zombies and bullets jerk although 120 pictures/s are presented | The game's C# advances sprites in 1/30 s steps and publishes bullets at the position of the last 60 Hz tick | Patch the IL of the app's copy (`dll_patch.py`, own metadata reader `cil.py`, no .NET SDK needed): sprites advance once per tick by the elapsed time, bullets are drawn between the last two ticks (draw code only, the logic keeps its positions; not while paused). Find methods by name, compare their code, and leave unknown versions alone. Shorter animation steps change the walking speed where the game loses one step per loop (0.3 to 2.5 % here): measure whole loops against the original and compensate. Look for new callers of the patched drawing method in the simulation after each update. Judge it with Movie Maker at `--fixed-fps 120` and follow one zombie or bullet from picture to picture: no still pictures, equal steps in odd and even pictures |
| The window opens in the middle at its default size every time | Godot does not remember it | Store the frame in the app's preferences and restore it in a hook on GodotWindow's `makeKeyAndOrderFront:` before the first show |
| Logging out or restarting is cancelled while the game runs | Godot answers NSTerminateCancel and closes the game itself afterwards; AppKit reports "cancelled by the user" for the quit event | Own handler for `kAEQuitApplication` that calls `terminate:` and sends no such answer |
| "Quit unexpectedly" when quitting while the game loads (Godot 4.8) | The engine deletes the C# side while .NET's finalizer thread still releases objects (`MonoGCHandleData::release`, null singleton); any asynchronous loading in C# makes it likely | End the process at `get_tree().root.tree_exited` (autoload `mac_system.gd`): the game has saved and all nodes are gone, the engine would only free memory. Leave fullscreen, a restart requested by the game and Movie Maker to the normal way. Test: quit 0.5 to 3 s after the window appears, 20 times |
| The minimise button is grey in fullscreen again (macOS 27) | `_userInterfaceItemIsTemporarilyDisabled:` of the window is asked as well | Return NO for `miniaturize:` while the game window is fullscreen |
| The display never sleeps; fullscreen entered or left with the green button is forgotten at the next start; English menus | `screen_set_keep_on` stays on in the background; the game stores the option only when its own check box is clicked; the template has no Chinese strings | Autoload `mac_system.gd`; `zh-Hans.lproj/Localizable.strings` with the template's English titles as keys, and `CFBundleDevelopmentRegion` |
| Custom cursor (white enlarged arrow) almost never shows, then flickers with the black system arrow while the mouse moves | Godot calls `-[NSCursor set]` only on shape changes. AppKit resets to the arrow through `-set`/`-_reallySet` (tracking areas, cursor rects, activation); the window server also shows the arrow on its own while AppKit still believes the custom cursor is current; Godot keeps one NSCursor per shape, so the addon's identical pictures for several shapes switch the displayed cursor many times a second. Async re-application lets the arrow through for a frame | Cursor keeper in `PvzHybridMac.m`: record the engine's cursor (return address in the MH_EXECUTE image), folded onto one object per picture+hotspot; inside the content (6 pt inset windowed, none fullscreen; active key window on top at the pointer, not live-resizing) replace other cursors synchronously in `-set`/`-_reallySet`/`-forceSet`; watch `CGSCurrentCursorSeed` (8 ms timer + view event hooks) and re-send with `-forceSet` when it moved without the game cursor; mirror `+_setOverrideCursor:type:` (nil clears only type 0 or the installing type) and back off while an AppKit override shows. `-forceSet` is `[self set]`, so guard re-entrancy. Diagnose with `tools/cursor_diag/cursor_diag.m`, a second injected library (hooks plus a 0.5 ms seed sampler); a test in the background cannot show the on-screen cursor, it takes real pointer moves. `PVZH_NO_CURSOR_KEEP=1` disables the keeper |
| In exclusive fullscreen nothing appears at the top edge; the only way back to a window is the game's settings. In every fullscreen the minimise button is grey | Godot's WINDOW_MODE_EXCLUSIVE_FULLSCREEN (used by 0.32) is native fullscreen plus `[NSApp setPresentationOptions:HideDock \| HideMenuBar]`. 0.34 and 0.35 call `WindowSetMode(3)`, the plain WINDOW_MODE_FULLSCREEN with an auto-hiding menu bar, where the next row applies. Godot's update_presentation_mode() returns early while a window still counts as exclusive, so after a native exit (title-bar green button) the options would never be reset | Swizzle `-[NSApplication setPresentationOptions:]` and turn HideMenuBar into AutoHideMenuBar (keep HideDock; an auto-hiding menu bar needs a hidden or auto-hiding Dock): the menu bar and the window's title bar slide in at the top. Reset to NSApplicationPresentationDefault after NSWindowDidExitFullScreenNotification and the private NSWindowDidFailToEnterFullScreenNotification when no window is fullscreen. AppKit disables minimize in fullscreen (`-[NSWindow _canMiniaturizeCheckingMask:forButtonEnabledState:]`, gated by the app config NSWindowAllowMiniturizeInFullScreen, which is not settable from outside); override it on the game window class and turn `miniaturize:`/`performMiniaturize:` in fullscreen into toggleFullScreen + miniaturize after the exit, with the request expiring after the transition timeout and cancelled on did-enter (AppKit drops toggleFullScreen: during a running transition without any notification). Tests stay windowed: the `fsprobe` test command exercises the mapping, the reset and the minimize-after-exit path. `PVZH_NO_FULLSCREEN_TITLEBAR=1` disables it |
| The fullscreen title bar only appears after holding the pointer at the top for seconds and slides in jerkily | macOS 26: the out-of-process MenuBarAgent decides (`_NSMenuBarHasLiveActivities`); its hot region is the whole notch band, it reveals after a dwell that restarts on every move and is blocked until the pointer moves. The title bar slide is an NSAnimation on a display link of the main run loop, which only advances between engine frames | From a run-loop observer, once per visit after ~100 ms in the band, call `+[NSMenu _requestMenuBarVisibility:lock:alreadyInState:completionBlock:]` (what AppKit's own gesture does); hide only what you showed, below the title bar, never while any menu (own: NSMenuDidBegin/EndTracking; other processes: pop-up-level windows hanging from the top) is open. Swizzle `-[_NSFullScreenMenuBarCompanionController setMenuBarRevealTarget:toolbarRevealTarget:duration:]` to duration 0 (instant title bar; menuBar 0 means hidden). Check type encodings, gate on the MenuBar feature flags, use a monotonic clock. Read MenuBarAgent's decisions with `log show --predicate 'subsystem == "com.apple.menubar"'`. Prove timing with a standalone fullscreen test app, not the game |
| Several seconds of stall before the main screen | The pack ships text .tres/.tscn (the exporter's convert-to-binary was off); Godot parses hundreds of character scenes synchronously on the main thread | Convert at build time inside a throw-away app copy with the engine's own ResourceSaver and add `.godot/exported/...` binaries + `<path>.remap` (the exporter's own mechanism). With .NET resources keep every loaded resource referenced (a GC race returns collected, empty instances). Never trust an in-process compare: gate with two separate processes (original vs converted pack) that dump every resource and instantiate every scene, allow only dependency-string format, extra .cs deps and container typing, keep properties that are null in the text out of the binary (setting nil makes an empty container), iterate until clean, and require the dump to cover the full list. C# setters that depend on property order cannot be converted (ResourceSaver reorders) and stay text. `hybrid_mac/binres/` |
| The white cursor flickers with the black arrow while the mouse moves, only while a program that operates the computer captures the screen | The window server shows the arrow after every pointer move with no call in the app; a main-thread restore only lands between engine frames | Guard thread in the dylib: polls `CGSCurrentCursorSeed` (0.25 ms while moving), re-sends the game cursor via the original `-_reallySet` when the change did not come from this process (all NSCursor hooks record their seed under one recursive mutex). Restoring within 1 ms still let the arrow reach some refreshes, so after 3 resets in 0.5 s a soft cursor takes over: hardware cursor hidden over the content, the picture drawn in a click-through child window moved by the guard thread. `PVZH_NO_CURSOR_GUARD=1` / `PVZH_NO_SOFT_CURSOR=1` off, `PVZH_SOFT_CURSOR_TEST=1` forces it. Diagnose with `tools/cursor_diag/cursor_diag.m` and the capture log of `replayd` |

**Test harness for Godot games** (the same dylib, only when `PVZH_TEST_SCRIPT` is set): it posts in-process NSEvents
(`click`, `move`, `drag`, `key`, `winsize`, `waitwin`, `log`, `quit`, in game logical coordinates) and logs `PVZH_TEST t=…`
lines to align with Movie Maker frames. No Accessibility permission is needed.
- Always use `--env HOME=<scratch>` so the user's `user://` saves are never touched.
- Before level tests, set the bool after `Backgrounder\0` in the scratch config.res to 1. The game pauses whenever its
  window is not focused.
- Give each test window its own position (`initial_position`): occluded Godot windows stop drawing.
- Never let a test go to fullscreen by itself: after a game crashed in real fullscreen, the whole screen froze until a restart.
  The library refuses fullscreen in test runs (`PVZH_TEST_ALLOW_FULLSCREEN=1` allows it), and each run should start on fresh
  settings, because the game stores its fullscreen option.
- macOS moves a covered background window to the efficiency cores: a recording then runs at a third of its speed. Compare
  the processor work of two versions in instructions (`proc_pid_rusage`), not in frame times.
- The game's "update available" window opens a few seconds after the start and takes the next click.
- Judge the picture rate only on a quiet Mac: the same scene ran at 102 pictures/s while other programs were rendering and at
  120.00 later. The graphics load of a process comes from the driver (IORegistry, `AppUsage`, `accumulatedGPUTime`), at the
  normal rate; without limits a window is held back by the exchange of its pictures with the window server, not by the GPU.
- Release templates reject scene paths and `--main-pack`. To switch scenes or settings in a test copy, use an
  override.cfg.
- C# test scenes cannot be used, because their classes are stripped from the release build.

**Updating to a new release of the same game.** Extract the new zip with `tools/deflate64/`. Then check:
- the Godot version string in the exe and in the pack header (the build script compares it with the template);
- the .NET version in runtimeconfig.json, and whether the assemblies are ReadyToRun;
- `dll_patch.py`: exit 3 means that one of the methods it relies on has changed. Compare their IL before adding a fingerprint;
- whether node names, properties and sound keys used by the add-ons still exist, and whether the game now does the same itself;
- the save code (format, migrations, what is written at the first start). Back up the `Csharp/` folder of the user data first;
- the pack's encryption flags;
- the shader md5 (the build script stops on an unknown one). If it changed, diff it against the previous original:
  when the two layer-mask functions are unchanged, `shader_intmask.py` still fits (it finds them by name), so add the new
  original/repaired md5 pair to the script's list; also scan every shader in the pack for
  `pow(2.0`/`mod(floor` bit decoding.

If the Godot and .NET versions are unchanged, rebuild without new downloads: take the engine binary (4.8: as
`godot_macos_release.arm64`; 4.7: `lipo -create` it back into `godot_macos_release.universal`) and the .NET runtime files from
the installed app (those listed in `Microsoft.NETCore.App.deps.json` go to `shared/Microsoft.NETCore.App/<version>/`,
`libhostfxr.dylib` to `host/fxr/<version>/`), and put the placeholders (`$binary`, `$name`, `$version` ...) back into
Info.plist. Do not leave the app's `Contents/Resources/data_*` folder in the template: the script keeps assemblies that are
already there, so the old game code would stay.

**Light acceptance for Godot builds.**
- Run in the background with `open -n -g --stdout … --args --windowed --write-movie <file>.avi --fixed-fps 30
  --quit-after N`. Movie Maker writes MJPEG frames (`00db` chunks) without any screen-recording permission.
- Check the log for .NET or script errors and for the game's own "resources ready" lines, and look at a few frames
  (loading screen, then title screen).
- Use a scratch `HOME` for test runs, so that real saves are never touched.
- Windowing, Retina, framing, fonts and frame cap belong to the game and Godot. Change them only if they misbehave on
  macOS.
