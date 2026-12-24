#!/bin/zsh
# binres: convert the text resources (.tres / .tscn) of the macOS 植物大战僵尸杂交重制版 app's pack to Godot binary
# resources (+ <path>.remap), as Godot's exporter does by default, and prove the result equivalent before it is used.
# Loading ~10,000 text resources on the main thread is most of the game's startup stall; binary copies load several
# times faster. Called by build_hybrid_app.sh (on by default; PVZH_BINARY_RESOURCES=0 skips it); also usable
# on its own.
#
# usage: zsh binres.sh <app> <out.pck> <work_dir>
#   app       a runnable 植物大战僵尸杂交版.app (launcher, engine, .NET data, Info.plist; signing not needed). Only read:
#             every run below uses a copy (APFS clone) with its own pack, signed ad hoc.
#   out.pck   result: the app's pack byte for byte + appended binaries, .remap entries and a new directory
#   work_dir  scratch directory (created; must be empty or absent). Heavy contents (app copies, dumps, packs) are
#             deleted on exit; work_dir/report/ (converter report, per-round gate summaries and mismatch lists,
#             binres_summary.txt) is kept. The caller deletes work_dir.
# Exit 0 only when the gate is clean on the exact pack written to out.pck; anything else exits non-zero and writes no
# out.pck.
#
# Steps (all engine runs: open -n -g -W, windowed, background, HOME=<work_dir>/.../home, quit by the script itself)
#  1. binres.py list: every text .tres/.tscn of the pack (no .remap yet) minus exclude.txt -> all.list; scenes.list;
#     textprops.tsv (members the text files assign, for the dumper).
#  2. Converter: app copy whose pack has res://MacPort/text_to_binary.gd as first autoload (override.cfg). It loads the
#     listed resources dependency first, keeps every one referenced for the whole run, refuses cache hits, saves
#     binaries with ResourceSaver, stamps the text uid and pre-filters with an in-process structural compare
#     (report.tsv; only status ok rows are candidates). Its own verify is NOT the gate.
#  3. World A (in parallel with 2): app copy of the ORIGINAL pack + res://MacPort/eq_dump.gd as first autoload. Two
#     processes: dump_res (all listed resources: uid, deps, full property tree, SceneState) and dump_inst (every listed
#     scene instantiated, node tree).
#  4. Round k: binres.py assemble (pack.k = pack + accepted binaries + remaps), binres.py packcheck, world B = app
#     copy of pack.k + eq_dump.gd, dump_res and dump_inst in two processes, binres.py gate A vs B. Allowed
#     differences: dependency string format, extra .cs dependencies, container typing with equal values. Any other
#     difference sends the resource (or the converted dependency that explains it) back to text and starts round k+1
#     on the smaller set; the loop ends at the first round with zero disallowed differences (fixed point), so the gate
#     always ran on the final pack. More than PVZH_BINRES_MAX_ROUNDS (default 8) rounds, an invalid comparison
#     (dumper did not finish, sections differ, "Handle is not initialized" in a dumper, unattributable difference) or
#     a packcheck problem: exit 1.
# Files: text_to_binary.gd (converter), eq_dump.gd (dumper), binres.py (list/override/select/assemble/packcheck/gate),
# exclude.txt (always text). Environment: PCK_PATCH_DIR (default: the parent hybrid_mac directory, pck_patch.py).
set -euo pipefail
[[ $# -eq 3 ]] || { echo "usage: zsh binres.sh <app> <out.pck> <work_dir>" >&2; exit 2; }
APP=${1:A}; OUT=${2:A}; WORK=$3
HERE=${0:A:h}
export PCK_PATCH_DIR=${PCK_PATCH_DIR:-${HERE:h}}
MAXROUNDS=${PVZH_BINRES_MAX_ROUNDS:-8}
BIN=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist")
PCK="$APP/Contents/Resources/$BIN.pck"
[[ -f "$PCK" && -x "$APP/Contents/MacOS/$BIN" ]] || { echo "binres: $APP is not a runnable app" >&2; exit 2; }
rm -f "$OUT"                                 # a failed run must not leave an earlier result behind
mkdir -p "$WORK"; WORK=${WORK:A}
[[ -z "$(ls -A "$WORK")" ]] || { echo "binres: work dir $WORK is not empty" >&2; exit 2; }
mkdir -p "$WORK/lists" "$WORK/report"
REP="$WORK/report"
# On an early exit, wait for the background world-A dumps first (their engines would keep running on deleted files).
cleanup() { [[ -n ${APID:-} ]] && { wait $APID 2>/dev/null || true; }; rm -rf "$WORK/apps" "$WORK/runs" "$WORK/packs" "$WORK/conv"; }
trap cleanup EXIT
T0=$SECONDS
py() { python3 -I "$HERE/binres.py" "$@"; }
log() { print -r -- "binres: [$(( SECONDS - T0 )) s] $*"; }

# make_app <name> <pck> <gd file> <autoload name>: app copy whose pack is <pck> + res://MacPort/<gd> as first autoload.
make_app() {
  local d="$WORK/apps/$1" gd=${3:t} op
  rm -rf "$d"; mkdir -p "$d"
  cp -c -R "$APP" "$d/"
  rm "$d/${APP:t}/Contents/Resources/$BIN.pck"
  op=$(py override "$2" "$4=\"*res://MacPort/$gd\"" "$d/override.cfg")
  python3 -I "$PCK_PATCH_DIR/pck_patch.py" patch "$2" "$d/${APP:t}/Contents/Resources/$BIN.pck" \
    --add "MacPort/$gd=$3" "$op" "override.cfg=$d/override.cfg" > "$d/pck_patch.log"
  codesign --force --deep --sign - "$d/${APP:t}" 2>/dev/null
}

# run_app <name> <run_dir> <stem> [--env K=V]...: one background, windowed engine run with HOME=<run_dir>/home_<stem>.
run_app() {
  local a="$WORK/apps/$1/${APP:t}" r=$2 s=$3; shift 3
  mkdir -p "$r/home_$s"
  # PVZH_NO_ASPECT_LOCK: the library must not store the place of these windows as the player's
  open -n -g -W --env HOME="$r/home_$s" --env PVZH_NO_ASPECT_LOCK=1 "$@" --stdout "$r/stdout_$s.log" --stderr "$r/stderr_$s.log" \
    -a "$a" --args --windowed --quit-after 3000
}

dump_run() {
  run_app world "$1" $2 --env PVZH_EQ_LIST="$WORK/lists/$([[ $2 == res ]] && echo all || echo scenes).list" \
    --env PVZH_EQ_OUT="$1/out" --env PVZH_EQ_MODE=$2 --env PVZH_EQ_PROPS="$WORK/lists/textprops.tsv"
}

# dump <world dir>: eq_dump.gd res and inst runs (two processes, in parallel) of the app copy apps/world. Both worlds
# run from the same paths (app at apps/world, HOME and output under runs/world, moved to <world dir> afterwards):
# some scenes store the working directory (the app's Contents/Resources) in node properties, e.g. FileDialog paths.
# A dumper run that ends without its DONE_<mode> file (the engine exited early) is repeated once, alone; the first
# attempt's logs are kept as std{out,err}_<mode>.try1.log. A second failure is left for the gate (INVALID).
dump() {
  local m pids=() w="$WORK/runs/world"
  rm -rf "$w"
  for m in res inst; do
    dump_run "$w" $m &
    pids+=($!)
  done
  for m in $pids; do wait $m; done
  for m in res inst; do
    if [[ ! -f "$w/out/DONE_$m" ]]; then
      log "warning: dumper $m of ${1:t} ended early (logs kept as std*_$m.try1.log); running it again"
      mv "$w/stdout_$m.log" "$w/stdout_$m.try1.log"; mv "$w/stderr_$m.log" "$w/stderr_$m.try1.log"
      rm -rf "$w/home_$m" "$w/out/dump_$m.txt"
      dump_run "$w" $m
    fi
  done
  rm -rf "$WORK/apps/world"
  mv "$w" "$1"
}

# 1. lists
py list "$PCK" "$HERE/exclude.txt" "$WORK/lists" | tee "$REP/list.txt"

# 2. + 3. converter and world A in parallel
make_app conv "$PCK" "$HERE/text_to_binary.gd" PvzhTextToBinary
make_app world "$PCK" "$HERE/eq_dump.gd" PvzhEqDump
log "converter and world A dumps started"
dump "$WORK/runs/A" &
APID=$!
run_app conv "$WORK/conv" convert --env PVZH_CONVERT_LIST="$WORK/lists/all.list" --env PVZH_CONVERT_OUT="$WORK/conv/out"
if [[ ! -f "$WORK/conv/out/DONE" ]]; then
  cp "$WORK/conv/stdout_convert.log" "$WORK/conv/stderr_convert.log" "$REP/" 2>/dev/null || true
  echo "binres: converter did not finish; see stderr_convert.log in the report folder" >&2; exit 1
fi
rm -rf "$WORK/apps/conv"
cp "$WORK/conv/out/report.tsv" "$REP/convert_report.tsv"
grep '^PVZH_CONVERT done' "$WORK/conv/stdout_convert.log" | sed 's/^/binres: /' || true
NH=$(grep -c 'Handle is not initialized' "$WORK/conv/stderr_convert.log" || true)
log "converter stderr: ${NH:-0} \"Handle is not initialized\" (gate decides; any lost data shows up there)"
if find "$WORK/conv/out/bin" -name '*.uidren' -print -quit | grep -q .; then
  echo "binres: converter left unrenamed .uidren files" >&2; exit 1
fi
py select "$WORK/conv/out/report.tsv" "$WORK/lists/accepted.1.list" | tee "$REP/select.txt"
wait $APID
APID=""
log "world A dumps done"

# 4. rounds until the gate is clean on the assembled pack
mkdir -p "$WORK/packs"
k=1; FINAL=""
while (( k <= MAXROUNDS )); do
  ACC="$WORK/lists/accepted.$k.list"
  py assemble "$PCK" "$WORK/packs/pack.$k.pck" "$ACC" "$WORK/conv/out/bin"
  py packcheck "$PCK" "$WORK/packs/pack.$k.pck" "$ACC" "$WORK/conv/out/bin" > "$REP/packcheck.$k.txt" \
    || { cat "$REP/packcheck.$k.txt" >&2; exit 1; }
  make_app world "$WORK/packs/pack.$k.pck" "$HERE/eq_dump.gd" PvzhEqDump
  dump "$WORK/runs/B$k"
  log "round $k: $(wc -l < "$ACC" | tr -d ' ') converted; gate"
  rc=0
  py gate "$WORK/runs/A" "$WORK/runs/B$k" "$WORK" "$ACC" "$REP/gate.$k" || rc=$?
  cp "$WORK/runs/B$k"/std*_*.log "$REP/gate.$k/" || true
  rm -rf "$WORK/runs/B$k"
  if (( rc == 0 )); then
    FINAL="$WORK/packs/pack.$k.pck"; break
  elif (( rc == 3 )); then
    grep -vxF -f "$REP/gate.$k/reject.list" "$ACC" > "$WORK/lists/accepted.$((k + 1)).list" || true
    rm -f "$WORK/packs/pack.$k.pck"
    k=$(( k + 1 ))
  else
    echo "binres: gate invalid in round $k; see $REP/gate.$k/summary.txt" >&2; exit 1
  fi
done
[[ -n "$FINAL" ]] || { echo "binres: no fixed point within $MAXROUNDS rounds; see $REP/gate.*" >&2; exit 1; }
mkdir -p "$REP/worldA"; cp "$WORK/runs/A"/std*_*.log "$REP/worldA/" || true

# Summary: accepted / kept-text counts with reasons.
{ cat "$REP/list.txt"; python3 -I - "$WORK/conv/out/report.tsv" "$WORK/lists" "$REP" $k; } > "$REP/binres_summary.txt" <<'EOF'
import collections, os, sys
report, lists, rep, k = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
rows = [l.rstrip('\n').split('\t') for l in open(report, encoding='utf-8')]
st = collections.Counter(r[1] for r in rows)
final = open(os.path.join(lists, 'accepted.%d.list' % k), encoding='utf-8').read().split()
print('listed text resources: %d' % len(rows))
print('converted (final, gate clean in round %d): %d' % (k, len(final)))
print('kept as text: %d' % (len(rows) - len(final)))
for s, n in sorted(st.items()):
    if s != 'ok':
        print('  converter status %-14s %d' % (s, n))
for i in range(1, k):
    rej = [l.rstrip('\n').split('\t') for l in open(os.path.join(rep, 'gate.%d' % i, 'reject.tsv'), encoding='utf-8')]
    why = collections.Counter(r[1].split(' (')[0].split(' in dependent')[0] for r in rej)
    print('  gate round %d rejected %d: %s' % (i, len(rej), dict(why)))
EOF
cat "$REP/binres_summary.txt" | sed 's/^/binres: /'
sed 's/^/binres: final gate: /' "$REP/gate.$k/summary.txt"
mv "$FINAL" "$OUT"
log "done: $OUT"
