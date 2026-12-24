#!/bin/zsh
# Build a native macOS (Apple Silicon) app from the Windows release of "植物大战僵尸杂交重制版" (a Godot .NET game).
# The game's managed C# assemblies are reused; in the app's copy of the game's own one, the walking animation and the
# drawing of bullets are adjusted for 120 Hz screens (hybrid_mac/dll_patch.py). The Windows engine binary and the Windows
# .NET runtime are replaced with the official macOS ones. The app gets a patched copy of the game's .pck (the user's pck
# is only read): one shader fix, three small GDScript add-ons and an override.cfg are appended by
# hybrid_mac/pck_patch.py (see "Game data" below).
#
# usage: zsh build_hybrid_app.sh <game_dir> <template_app> <dotnet_runtime_dir> <out_dir> [--install]
#   game_dir            extracted Windows game folder (contains *.pck and data_PlantsVsZombies_windows_x86_64/)
#   template_app        macos_template.app from Godot_v<E>-stable_mono_export_templates.tpz (templates/macos.zip), E = the
#                       engine version of the game: 4.7 for 0.30 to 0.34, 4.8 for 0.35 (checked below)
#                       https://github.com/godotengine/godot-builds/releases/tag/<E>-stable (with SHA512-SUMS.txt)
#   dotnet_runtime_dir  extracted dotnet-runtime-<N>-osx-arm64.tar.gz, N = the game's .NET, any patch version: 9.0.x for
#                       0.30 to 0.34, 10.0.x for 0.35 (checked below)
#                       https://builds.dotnet.microsoft.com/dotnet/Runtime/<N>/dotnet-runtime-<N>-osx-arm64.tar.gz
#                       (hashes: https://builds.dotnet.microsoft.com/dotnet/release-metadata/<9.0|10.0>/releases.json)
#   out_dir             where 植物大战僵尸杂交版.app is written (updated in place)
#
# Bundle layout: Contents/MacOS/PvZHybrid is a small launcher (hybrid_mac/launcher.c) that execv()s the Godot engine
# Contents/MacOS/PvZHybrid.bin with DYLD_INSERT_LIBRARIES=Contents/Frameworks/libPvzHybridMac.dylib and the arguments
# unchanged (the engine finds Contents/Resources/PvZHybrid.pck by its base name; release templates reject --main-pack).
# The library (hybrid_mac/PvzHybridMac.m) keeps the window in shape and in its place, adds what macOS expects of an app
# (cursor, fullscreen title bar, quit event, menu item) and holds the PVZH_TEST_SCRIPT test driver, which is inactive
# unless that variable is set. res://override.cfg in the app's pack (hybrid_mac/override.cfg) registers the add-on
# autoloads and turns vsync on.
#
# Text resources: the pack's ~10,000 .tres/.tscn are converted to Godot binary resources (+ .remap entries) by
# hybrid_mac/binres/binres.sh, which runs the assembled app copy to convert and then proves the converted pack
# equivalent to the original with a two-process dump comparison before it is used (see "Binary resources" below).
#
# Environment: CROSSGEN=<tools/crossgen2 of the NuGet package microsoft.netcore.app.crossgen2.osx-arm64, same version as the
# runtime> compiles the game's assemblies ahead of time (recommended from 0.35 on, see ".NET" below); ICONPNG (optional
# icon source); PVZH_SHADER_FIX=0 skips the character-shader fix (only for a future game
# version whose shader no longer needs it; the build otherwise stops when the shader is not a known one);
# PVZH_BINARY_RESOURCES=0 skips the binary-resource conversion (the app then loads the text resources, slower start);
# PVZH_BINRES_REPORT_DIR=<dir> keeps the conversion's report and gate summaries (small text files) there.
set -euo pipefail
GAME=$1; TPL=$2; RT=$3; OUT=$4; INSTALL=0
[[ "${5:-}" == "--install" ]] && INSTALL=1

NAME="植物大战僵尸杂交版"
BIN="PvZHybrid"
BUNDLE_ID="local.pvzmac.hybrid030"           # kept from the first (0.30) build so macOS sees the same app
ASM="PlantsVsZombies"                      # dotnet/project/assembly_name in project.binary
WINDATA="$GAME/data_${ASM}_windows_x86_64"
PCKS=("$GAME"/*.pck(N))
(( ${#PCKS} == 1 )) || { echo "error: $GAME must hold one .pck, it has ${#PCKS}" >&2; exit 1; }
PCK=$PCKS[1]
ICONPNG=${ICONPNG:-}                       # 256x256 PNG extracted from the pack's icon.png (optional)
PVZH_SHADER_FIX=${PVZH_SHADER_FIX:-1}
PVZH_BINARY_RESOURCES=${PVZH_BINARY_RESOURCES:-1}
# Game version from the pack name, e.g. 植物大战僵尸杂交版发布版0.31.0.Csharp.pck -> 0.31.0
VERSION=$(print -r -- "${PCK:t}" | grep -oE '[0-9]+(\.[0-9]+){2}' | head -1 || true)
[[ -n "$VERSION" ]] || VERSION="0.0.0"
# The engine and the runtime must be the ones the game was made with.
NETVER=$(ls "$RT/shared/Microsoft.NETCore.App")
ENGINE=$(python3 -I -c 'import struct, sys
m, f, a, b, c = struct.unpack("<4s4I", open(sys.argv[1], "rb").read(20)); assert m == b"GDPC"
print("%d.%d" % (a, b) + (".%d" % c if c else ""))' "$PCK")
TFM=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["runtimeOptions"]["tfm"])' "$WINDATA/$ASM.runtimeconfig.json")
[[ "$NETVER" != *$'\n'* && "net${NETVER%.*}" == "$TFM" ]] || { echo "error: the game needs $TFM, the runtime is $NETVER" >&2; exit 1; }
LC_ALL=C grep -aq "$ENGINE.stable.mono.official" "$TPL"/Contents/MacOS/godot_macos_release.* || { echo "error: the game needs the template of Godot $ENGINE mono" >&2; exit 1; }
echo "game $VERSION, Godot $ENGINE, .NET $NETVER"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pvzhybrid.XXXXXX")
trap 'rm -rf "$WORK"' EXIT                  # the work dir holds a full app copy (and, during binres, several)
APP="$WORK/$NAME.app"
ditto "$TPL" "$APP"

# Engine: the official release template for arm64 (from 4.8 on a file of its own, before that part of a universal one). It
# runs as <binary>.bin behind the launcher below.
RELEASE="$APP/Contents/MacOS/godot_macos_release"
if [[ -f "$RELEASE.arm64" ]]; then
  mv "$RELEASE.arm64" "$APP/Contents/MacOS/$BIN.bin"
else
  lipo -thin arm64 "$RELEASE.universal" -output "$APP/Contents/MacOS/$BIN.bin"
fi
find "$APP/Contents/MacOS" -name 'godot_macos_*' -delete      # the other binaries of the template
chmod +x "$APP/Contents/MacOS/$BIN.bin"
MINOS=$(vtool -show-build "$APP/Contents/MacOS/$BIN.bin" | awk '/minos/ {print $2; exit}')

# Launcher (CFBundleExecutable) and the in-process helper library.
HM="${0:A:h}/hybrid_mac"
mkdir -p "$APP/Contents/Frameworks"
clang -arch arm64 -mmacosx-version-min=$MINOS -O2 -Wall -o "$APP/Contents/MacOS/$BIN" "$HM/launcher.c"
clang -arch arm64 -mmacosx-version-min=$MINOS -O2 -Wall -fobjc-arc -dynamiclib -framework AppKit -framework QuartzCore \
  -install_name @rpath/libPvzHybridMac.dylib -o "$APP/Contents/Frameworks/libPvzHybridMac.dylib" "$HM/PvzHybridMac.m"

# Game data: the Windows .pck is platform independent; Godot loads <binary>.pck from Contents/Resources.
# The app's copy is patched by hybrid_mac/pck_patch.py: the original bytes are copied unchanged, the new files and a new
# directory are appended, and the header's directory offset is updated (about 3.6 MB more, mostly the new
# directory; nothing is re-encoded).
#  - addons/AdobeAnimateEditor/Rendering/AdobeAnimateManagedMultiMesh.gdshader: the character renderer's layer-mask
#    decoding rewritten with integer ops (hybrid_mac/shader_intmask.py). On Apple GPUs the
#    original float decoding hides visible body parts (normal zombie's tie and outer arm, parts of other characters).
#  - MacPort/ui_sfx_patch.gd: plays the game's own ButtonPress / GraveButtonPress entries (identical to the original
#    PvZ buttonclick.ogg / gravebutton.ogg) on buttons the game data leaves silent on every platform.
#  - MacPort/packet_name_tooltip.gd: plant-name tooltip under a hovered seed packet (not in the 0.31 remake).
#  - MacPort/mac_system.gd: the display may sleep while the game is in the background, and the game's fullscreen setting
#    follows the window.
#  - override.cfg: project-setting overrides (the three autoloads above, vsync on). Godot reads res://override.cfg and
#    then <binary dir>/override.cfg; keeping it in the pack keeps Contents/MacOS code-only, so the bundle passes
#    `codesign --verify --deep --strict`. A test copy can still add Contents/MacOS/override.cfg on top.
SHADER="addons/AdobeAnimateEditor/Rendering/AdobeAnimateManagedMultiMesh.gdshader"
# Known originals and their repaired results. The layer-mask functions are identical in all of them.
#   0.31-0.33: 4e4ed18d3e1dbd210923a685ed3c8f22 (43677 bytes) -> 036826df28b26760ccf57f686c5e0320
#   0.34:      ee22347c22fd7a0c1acbc34005e0c731 (44410 bytes) -> 6d31b0d6d6ab65c70231a15909ee6fbb
#   0.35:      c2beceffb884be5d3e32701b087dc9df (44492 bytes) -> 964e2bfd632da743a6a89d4ec9b2a7c1 (other lookups changed)
PCKARGS=(--add "MacPort/ui_sfx_patch.gd=$HM/ui_sfx_patch.gd"
         --add "MacPort/packet_name_tooltip.gd=$HM/packet_name_tooltip.gd"
         --add "MacPort/mac_system.gd=$HM/mac_system.gd"
         --add "override.cfg=$HM/override.cfg")
if [[ "$PVZH_SHADER_FIX" != 0 ]]; then
  python3 -I "$HM/pck_patch.py" extract "$PCK" "$SHADER" "$WORK/shader.gdshader"
  SHADER_MD5=$(md5 -q "$WORK/shader.gdshader")
  case "$SHADER_MD5" in
    4e4ed18d3e1dbd210923a685ed3c8f22) SHADER_FIXED_MD5="036826df28b26760ccf57f686c5e0320" ;;
    ee22347c22fd7a0c1acbc34005e0c731) SHADER_FIXED_MD5="6d31b0d6d6ab65c70231a15909ee6fbb" ;;
    c2beceffb884be5d3e32701b087dc9df) SHADER_FIXED_MD5="964e2bfd632da743a6a89d4ec9b2a7c1" ;;
    *)
      echo "error: $SHADER in this pack ($SHADER_MD5) is not a known version. Check whether the layer-mask fix" >&2
      echo "       (hybrid_mac/shader_intmask.py) is still needed and update it," >&2
      echo "       or build with PVZH_SHADER_FIX=0." >&2
      exit 1 ;;
  esac
  python3 -I "$HM/shader_intmask.py" "$WORK/shader.gdshader" "$WORK/shader.fixed.gdshader"
  [[ $(md5 -q "$WORK/shader.fixed.gdshader") == "$SHADER_FIXED_MD5" ]] || { echo "error: shader patch result differs" >&2; exit 1; }
  PCKARGS=(--expect "$SHADER=$SHADER_MD5" --replace "$SHADER=$WORK/shader.fixed.gdshader" "${PCKARGS[@]}")
else
  echo "warning: PVZH_SHADER_FIX=0, character shader left unpatched" >&2
fi
python3 -I "$HM/pck_patch.py" patch "$PCK" "$APP/Contents/Resources/$BIN.pck" "${PCKARGS[@]}"

# .NET: Godot looks for data_<assembly>_<platform>_<arch> next to the pack. Self-contained osx-arm64 runtime plus the
# game's managed assemblies (IL, platform independent). Windows-native runtime files and the win-x64 framework
# assemblies are left out; deps.json is retargeted to osx-arm64 below.
DATA="$APP/Contents/Resources/data_${ASM}_macos_arm64"
mkdir -p "$DATA"
ditto "$RT/shared/Microsoft.NETCore.App/$NETVER" "$DATA"
cp "$RT/host/fxr/$NETVER/libhostfxr.dylib" "$DATA/"
python3 -I - "$WINDATA" "$DATA" "$WORK/own.txt" <<'EOF'
import os, sys, shutil, struct
src, dst, own = sys.argv[1], sys.argv[2], open(sys.argv[3], 'w', encoding='utf-8')
def is_managed(path):
    try:
        with open(path, 'rb') as f:
            d = f.read(4096)
        if d[:2] != b'MZ': return False
        pe = struct.unpack('<I', d[0x3c:0x40])[0]
        magic = struct.unpack('<H', d[pe+24:pe+26])[0]
        dd = pe + 24 + (96 if magic == 0x10b else 112)
        clr_rva = struct.unpack('<I', d[dd+14*8:dd+14*8+4])[0]
        return clr_rva != 0
    except Exception:
        return False
copied = 0
for root, dirs, files in os.walk(src):
    rel = os.path.relpath(root, src)
    for fn in files:
        p = os.path.join(root, fn)
        if fn.endswith('.deps.json'): continue
        if fn.endswith('.runtimeconfig.json') or fn.endswith('.pdb'):
            pass
        elif not (fn.lower().endswith('.dll') and is_managed(p)):
            continue                                   # Windows native: coreclr.dll, hostfxr.dll, msquic.dll, *.exe ...
        out = os.path.join(dst, rel, fn) if rel != '.' else os.path.join(dst, fn)
        if rel == '.' and os.path.exists(out):
            continue                                   # framework assembly: keep the osx-arm64 build
        os.makedirs(os.path.dirname(out), exist_ok=True)
        shutil.copy2(p, out); copied += 1
        if rel == '.' and fn.endswith('.dll'): own.write(out + '\n')          # the game's own assemblies, no translations
print('managed files copied:', copied)
EOF
# From 0.35 on the assemblies are published "ReadyToRun": beside the IL they hold machine code for Windows x64, and the
# arm64 runtime refuses the file. hybrid_mac/strip_r2r.py puts IL, metadata and resources into a plain ARM64 assembly.
while IFS= read -r f; do
  rc=0; python3 -I "$HM/strip_r2r.py" "$f" "$f" || rc=$?                       # 3: there is no machine code in it
  (( rc == 0 || rc == 3 )) || { echo "error: hybrid_mac/strip_r2r.py failed" >&2; exit 1; }
done < "$WORK/own.txt"
# Without ReadyToRun (0.30 to 0.34) a win-x64 publish still marks the game assembly x64-only (PE32+, Machine AMD64,
# IL-only). The arm64 CoreCLR binder rejects it with CLR_E_BIND_ARCHITECTURE_MISMATCH (0x80132006), which Godot reports as
# "Failed to get GodotPlugins initialization function pointer". Marking it ARM64 is enough.
python3 -I - "$WORK/own.txt" <<'EOF'
import struct, sys
for p in open(sys.argv[1], encoding='utf-8').read().split('\n')[:-1]:
    with open(p, 'r+b') as f:
        d = f.read(4096); pe = struct.unpack('<I', d[0x3c:0x40])[0]
        machine, magic = struct.unpack('<H', d[pe+4:pe+6])[0], struct.unpack('<H', d[pe+24:pe+26])[0]
        if magic == 0x20b and machine == 0x8664:                                  # what is left is IL-only (strip_r2r.py)
            f.seek(pe + 4); f.write(struct.pack('<H', 0xAA64)); print('marked ARM64:', p.rsplit('/', 1)[1])
EOF
# Zombies and bullets move in every picture of a 120 Hz screen (what and why: the header of hybrid_mac/dll_patch.py). The
# patch looks for exactly the code it knows (0.34 and 0.35); with any other (a new game version) the assembly stays as it is.
rc=0; python3 -I "$HM/dll_patch.py" "$DATA/$ASM.dll" "$WORK/$ASM.smooth.dll" || rc=$?
case $rc in
  0) mv "$WORK/$ASM.smooth.dll" "$DATA/$ASM.dll" ;;
  3) echo "warning: hybrid_mac/dll_patch.py does not know this game version; zombies and bullets move at 30 and 60 Hz" >&2
     [[ "$VERSION" != 0.3[45].0 ]] || { echo "error: it should know $VERSION" >&2; exit 1; } ;;
  *) echo "error: hybrid_mac/dll_patch.py failed" >&2; exit 1 ;;
esac
# Machine code for Apple Silicon instead of the x64 code removed above. Without it everything still works, but each method is
# compiled when it is first used: a slower start and small hitches when something new appears. The runtime compiles hot
# methods again anyway. The assemblies must be final here: code for changed IL would be wrong.
if [[ -n "${CROSSGEN:-}" ]]; then
  mkdir -p "$WORK/r2r"
  while IFS= read -r f; do
    [[ "${f:t}" == Microsoft.CodeAnalysis* ]] && continue                       # only used to compile mods; IL on Windows too
    "$CROSSGEN" "$f" -o "$WORK/r2r/${f:t}" -r "$DATA/*.dll" --targetos osx --targetarch arm64 -O --parallelism 8 >/dev/null
  done < "$WORK/own.txt"
  for f in "$WORK"/r2r/*.dll; do mv "$f" "$DATA/${f:t}"; done
  echo "compiled for arm64: $(cd "$DATA" && du -ch PlantsVsZombies.dll GodotSharp.dll | tail -1 | cut -f1)"
elif [[ "$TFM" != net9.0 ]]; then
  echo "warning: CROSSGEN is not set; the game compiles its code while it runs (slower start, small hitches)" >&2
fi
# deps.json: retarget the win-x64 manifest to osx-arm64 and list the macOS runtime pack (the win-x64 one names
# Windows-only files).
python3 -I - "$WINDATA/$ASM.deps.json" "$DATA/$ASM.deps.json" "$RT/shared/Microsoft.NETCore.App/$NETVER" "$NETVER" <<'EOF'
import json, os, sys
src, dst, rtdir, ver = sys.argv[1:5]
d = json.load(open(src))
old_t = d['runtimeTarget']['name']                     # .NETCoreApp,Version=v9.0/win-x64
new_t = old_t.rsplit('/', 1)[0] + '/osx-arm64'
d['runtimeTarget']['name'] = new_t
tgt = d['targets'].pop(old_t)
pack_key = 'runtimepack.Microsoft.NETCore.App.Runtime.osx-arm64/' + ver
runtime = {f: {} for f in sorted(os.listdir(rtdir)) if f.endswith('.dll')}
native = {f: {} for f in sorted(os.listdir(rtdir)) if f.endswith('.dylib')}
native['libhostfxr.dylib'] = {}
newtgt = {}
for k, v in tgt.items():
    if k.startswith('runtimepack.Microsoft.NETCore.App.Runtime.'):
        newtgt[pack_key] = {'runtime': runtime, 'native': native}
    else:
        newtgt[k] = v
d['targets'][new_t] = newtgt
libs = {}
for k, v in d['libraries'].items():
    libs[pack_key if k.startswith('runtimepack.Microsoft.NETCore.App.Runtime.') else k] = v
d['libraries'] = libs
json.dump(d, open(dst, 'w'), indent=2)
print('deps.json retargeted to', new_t, 'runtime', len(runtime), 'native', len(native))
EOF
python3 -I - "$DATA/$ASM.runtimeconfig.json" "$NETVER" <<'EOF'
import json, sys
p, ver = sys.argv[1], sys.argv[2]
d = json.load(open(p))
for fw in d['runtimeOptions'].get('includedFrameworks', []):
    if fw['name'] == 'Microsoft.NETCore.App': fw['version'] = ver
json.dump(d, open(p, 'w'), indent=2)
EOF

# Info.plist placeholders of the Godot template.
python3 -I - "$APP/Contents/Info.plist" "$BIN" "$NAME" "$BUNDLE_ID" "$VERSION" "$ENGINE" "${NETVER%.*}" "$MINOS" <<'EOF'
import sys
p, binary, name, bid, ver, engine, net, minos = sys.argv[1:9]
s = open(p, encoding='utf-8').read()
rep = {
    '$binary': binary, '$name': name, '$bundle_identifier': bid,
    '$short_version': ver, '$version': ver + '.0', '$signature': '????',
    '$platfbuild': '', '$sdkver': '', '$sdkbuild': '', '$sdkname': '', '$xcodever': '', '$xcodebuild': '',
    '$copyright': 'Game: 植物大战僵尸杂交重制版 %s (user-supplied). Engine: Godot %s (MIT), .NET %s (MIT).' % (ver, engine, net),
    '$app_category': 'games', '$min_version_arm64': minos, '$min_version_x86_64': '10.13',                # up to 4.7
    '$min_version_common': minos, '$arch_priority': '\t\t<string>arm64</string>',   # from 4.8 on
    '$min_version_info': '\t\t<key>arm64</key>\n\t\t<string>%s</string>' % minos,
    '$highres': '\t<true/>', '$liquid_glass_icon': '', '$usage_descriptions': '', '$additional_plist_content': '',
}
for k in sorted(rep, key=len, reverse=True):
    s = s.replace(k, rep[k])
assert '$' not in s, [l for l in s.splitlines() if '$' in l]
open(p, 'w', encoding='utf-8').write(s)
EOF
# Chinese menu titles (hybrid_mac/zh-Hans.strings); the template's menus are English in every language.
mkdir -p "$APP/Contents/Resources/zh-Hans.lproj" "$APP/Contents/Resources/en.lproj"
cp "$HM/zh-Hans.strings" "$APP/Contents/Resources/zh-Hans.lproj/Localizable.strings"
: > "$APP/Contents/Resources/en.lproj/Localizable.strings"
plutil -replace CFBundleDevelopmentRegion -string zh-Hans "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# Icon from the game's own icon.png.
if [[ -n "$ICONPNG" && -f "$ICONPNG" ]]; then
  SET="$WORK/icon.iconset"; mkdir -p "$SET"
  for s in 16 32 128 256; do
    sips -z $s $s "$ICONPNG" --out "$SET/icon_${s}x${s}.png" >/dev/null
    d=$((s*2)); sips -z $d $d "$ICONPNG" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$SET" -o "$APP/Contents/Resources/icon.icns"
fi

# Files from a browser download carry com.apple.quarantine, and macOS does not open a marked app that is signed ad hoc: the
# next step would fail.
xattr -r -d com.apple.quarantine "$APP" 2>/dev/null || true

# Binary resources: Godot's exporter normally converts text resources to its binary format; the game's pack ships them
# as text, and parsing them on the main thread is most of the startup stall (0.32.1: characterSceneMs ~7.8 s -> ~1.5 s).
# hybrid_mac/binres/binres.sh converts them inside a throw-away copy of this app (ResourceSaver, every loaded
# resource kept referenced so no .NET-collected resource is ever saved), then gates the result: world A (this pack)
# and world B (the converted pack) each dump every listed resource and instantiate every listed scene in a separate
# process, and any difference other than dependency-string format, extra .cs dependencies or container typing with
# equal values sends the resource back to text; it repeats until the gate is clean on the exact pack it returns.
# The originals stay in the pack (binaries and .remap files are appended by pck_patch.py). If the gate cannot be made
# clean the build stops (no silent fallback: a shipped app is either gate-clean or built with PVZH_BINARY_RESOURCES=0).
if [[ "$PVZH_BINARY_RESOURCES" != 0 ]]; then
  if ! zsh "$HM/binres/binres.sh" "$APP" "$WORK/$BIN.binres.pck" "$WORK/binres"; then
    REPORT=$(mktemp -d "${TMPDIR:-/tmp}/pvzhybrid-binres-report.XXXXXX")
    cp -R "$WORK/binres/report/." "$REPORT/" 2>/dev/null || true
    echo "error: binary-resource conversion did not pass its equivalence gate; reports in $REPORT" >&2
    echo "       Build with PVZH_BINARY_RESOURCES=0 to ship the unconverted (text) pack." >&2
    exit 1
  fi
  mv "$WORK/$BIN.binres.pck" "$APP/Contents/Resources/$BIN.pck"
  if [[ -n "${PVZH_BINRES_REPORT_DIR:-}" ]]; then        # optional: keep the converter report and gate summaries
    mkdir -p "$PVZH_BINRES_REPORT_DIR"; cp -R "$WORK/binres/report/." "$PVZH_BINRES_REPORT_DIR/"
  fi
  rm -rf "$WORK/binres"
else
  echo "warning: PVZH_BINARY_RESOURCES=0, text resources left unconverted (slower startup)" >&2
fi

codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

mkdir -p "$OUT/$NAME.app"
rsync -a --delete "$APP/" "$OUT/$NAME.app/"
if (( INSTALL )); then
  mkdir -p "/Applications/$NAME.app"
  rsync -a --delete "$APP/" "/Applications/$NAME.app/"
  codesign --verify --deep "/Applications/$NAME.app"
  touch "/Applications/$NAME.app"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/$NAME.app"
  echo "Installed /Applications/$NAME.app"
fi
rm -rf "$WORK"
echo "Done: $OUT/$NAME.app"
