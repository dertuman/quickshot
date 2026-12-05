#!/bin/zsh
# Repeatable recording benchmark against the running QuickShot app.
#
#   tests/bench/bench.sh [--display ID] [--seconds 60] [--label NAME] [--out DIR] [--no-camera]
#                        [--mic NAME|none] [--no-system-audio] [-- extra quickshotctl start flags]
#
# Covers the display with a test pattern that changes every frame (frame counter barcode, a flash every
# second) and plays white noise with a burst on every flash to BlackHole (silent). Records the whole
# display at full resolution with the camera bubble, the mic (BlackHole by default, so the mic path gets
# the same known signal) and computer audio, while sampling CPU, GPU and energy. Then reads every frame
# back and prints dropped frames, A/V offset and drift, audio bandwidth, clipping and load.
# Needs BlackHole 2ch (brew install blackhole-2ch). Nothing is played on speakers.
set -e
cd "$(dirname "$0")/../.."
CTL=${QUICKSHOTCTL:-/Applications/QuickShot.app/Contents/Resources/quickshotctl}
DISPLAY_ID="" SECONDS_=60 LABEL=run OUT=${TMPDIR:-/tmp}/qsbench CAMERA=(--camera default) MIC="BlackHole 2ch" SYS=(--system-audio)
EXTRA=()
while (( $# )); do
  case $1 in
    --display) DISPLAY_ID=$2; shift ;;
    --seconds) SECONDS_=$2; shift ;;
    --label) LABEL=$2; shift ;;
    --out) OUT=$2; shift ;;
    --no-camera) CAMERA=() ;;
    --mic) MIC=$2; shift ;;
    --no-system-audio) SYS=() ;;
    --) shift; EXTRA=("$@"); break ;;
    *) echo "unknown flag $1" >&2; exit 2 ;;
  esac
  shift
done
mkdir -p "$OUT"
BIN="$OUT/qsbench"
if [[ ! -x $BIN || tests/bench/qsbench.swift -nt $BIN ]]; then swiftc -O -o "$BIN" tests/bench/qsbench.swift; fi

SOURCES=$("$CTL" sources)
read -r DISPLAY_ID W H <<<"$(python3 -c '
import json,sys
d=json.loads(sys.argv[1])["displays"]; want=sys.argv[2]
m=[x for x in d if str(x["id"])==want] if want else [x for x in d if x["x"]==0 and x["y"]==0]
x=m[0]; print(x["id"], int(x["width"]), int(x["height"]))' "$SOURCES" "$DISPLAY_ID")"

STAMP=$(date +%H%M%S)
RUN="$OUT/$LABEL-$STAMP"
MOV="$RUN.mp4"
MICARGS=()
[[ $MIC != none ]] && MICARGS=(--mic "$MIC")

"$BIN" pattern --display "$DISPLAY_ID" --log "$RUN.pattern.json" &
PATTERN=$!
cleanup() { kill $PATTERN $TOP $GPU 2>/dev/null || true }
trap cleanup EXIT
sleep 2

# Load: system CPU and per-process CPU/energy (top), GPU utilisation (ioreg), once a second.
top -l 0 -s 1 -n 12 -o cpu -stats pid,command,cpu,power > "$RUN.top.txt" &
TOP=$!
( while true; do ioreg -r -d 1 -c IOAccelerator | grep -o '"Device Utilization %"=[0-9]*' | head -1 | cut -d= -f2; sleep 1; done ) > "$RUN.gpu.txt" &
GPU=$!

"$CTL" start --display "$DISPLAY_ID" --rect 0 0 "$W" "$H" --output "$MOV" "${MICARGS[@]}" "${SYS[@]}" "${CAMERA[@]}" "${EXTRA[@]}" > "$RUN.start.json"
sleep "$SECONDS_"
STOP_T0=$(python3 -c 'import time; print(time.time())')
"$CTL" --timeout 300 stop > "$RUN.stop.json"
SAVE_S=$(python3 -c "import time; print(round(time.time()-$STOP_T0,2))")
kill $TOP $GPU 2>/dev/null || true
kill -INT $PATTERN; wait $PATTERN 2>/dev/null || true
trap - EXIT

"$BIN" analyze "$MOV" --pattern "$RUN.pattern.json" --json "$RUN.analysis.json" > /dev/null
python3 - "$RUN" "$SAVE_S" <<'EOF'
import json, re, sys, statistics as st
run, save = sys.argv[1], float(sys.argv[2])
a = json.load(open(run + ".analysis.json"))
stop = json.load(open(run + ".stop.json"))
sysc, procs, cur = [], {}, None
for line in open(run + ".top.txt"):
    m = re.match(r"CPU usage: ([\d.]+)% user, ([\d.]+)% sys", line)
    if m: cur = float(m[1]) + float(m[2]); sysc.append(cur); continue
    f = line.split()
    if len(f) >= 4 and f[0].isdigit():
        try: procs.setdefault(" ".join(f[1:-2]), []).append((float(f[-2]), float(f[-1])))
        except ValueError: pass
sysc = sysc[1:]  # first top sample is since boot
gpu = [int(x) for x in open(run + ".gpu.txt").read().split() if x.isdigit()]
def mean(xs): return round(st.mean(xs), 1) if xs else 0
n = max(1, len(sysc))
top = sorted(((k, sum(c for c, _ in v) / n, sum(p for _, p in v) / n) for k, v in procs.items()), key=lambda r: -r[1])[:6]
a["load"] = {"system_cpu_pct": mean(sysc), "system_cpu_pct_max": max(sysc or [0]), "gpu_pct": mean(gpu), "gpu_pct_max": max(gpu or [0]),
             "top": [{"proc": k, "cpu_pct": round(c, 1), "power": round(p, 1)} for k, c, p in top]}
a["save_s"] = save
a["writer"] = stop.get("stats")
json.dump(a, open(run + ".analysis.json", "w"), indent=1, sort_keys=True)
v = a["video"]
print(f"== {run}")
print(f"video {v['codec']} {v['width']}x{v['height']} {v['mbps']} Mbps  frames {v['frames']}  fps {v['fps']}  pattern {v['pattern_hz']}Hz  dropped {v['dropped']} ({v['dropped_pct']}%)  dup {v['duplicates']}  uneven {v['uneven']}  late {v['late_frames']}  missed-slots {v['missed_slots']}  unreadable {v['unreadable']}  pattern-missed {v['pattern_missed']}  gap p99/max {v['gap_ms_p99']}/{v['gap_ms_max']} ms  jitter p99 {v['jitter_ms_p99']} ms")
for i, au in enumerate(a["audio"]):
    print(f"audio[{i}] {au.get('codec')} {au.get('rate')}Hz {au.get('channels')}ch {au.get('kbps')}kbps  rolloff-10dB {au.get('rolloff_10db_hz')} Hz  bands {au.get('band_db')}  ripple {au.get('ripple_db')} dB  clipped {au.get('clipped_samples')}  dropouts {au.get('dropouts')}  A/V {au.get('av_offset_ms')} ms (spread {au.get('av_offset_spread_ms')}, drift {au.get('av_drift_ms_per_min')} ms/min, {au.get('av_pairs')} pairs)")
p = a.get("pattern", {})
print(f"mac stutter: pattern missed {p.get('missed')} of {p.get('frames')} display frames, interval p99 {round(p.get('interval_ms_p99',0),1)} max {round(p.get('interval_ms_max',0),1)} ms")
L = a["load"]
print(f"load: system CPU {L['system_cpu_pct']}% (max {L['system_cpu_pct_max']})  GPU {L['gpu_pct']}% (max {L['gpu_pct_max']})  " + ", ".join(f"{t['proc']} {t['cpu_pct']}%/{t['power']}" for t in L['top']))
print(f"save {save}s  file {a['mb']} MB  writer {a.get('writer')}")
EOF
