#!/usr/bin/env bash
# render-job.sh <private-checkout> <project>
# Voice → assemble → check → render → loudness → preview. Prints steps and numbers only:
# the logs of a public repo are public, so no script text, file contents or keys are echoed.
set -euo pipefail
PRIV="$1"; P="$2"
DIR="$PRIV/videos/$P"
MODES="$PRIV/skills/animo-video/modes"
L="$MODES/hyperframes/hyperframes/scripts/plugin-cli.mjs"
AUDIO="$MODES/hyperframes/media-use/audio/scripts/audio.mjs"
EXPL="$MODES/explainer/scripts"
hf() { node "$L" --cli-version "$HF_CLI_VERSION" "$@"; }
mkdir -p "$DIR/out"
cd "$DIR"

kind=$(python3 -c "import json;p=json.load(open('project.json'));print('explainer' if 'scenes' in p else 'custom')")
echo "::group::voice"
if [ "$kind" = explainer ] && python3 -c "import json,sys;p=json.load(open('project.json'));sys.exit(0 if any(s.get('say') for s in p['scenes']) else 1)"; then
  lang=$(python3 -c "import json;print(json.load(open('project.json')).get('lang','en'))")
  model=small; [ "$lang" = en ] && model=small.en
  # Warm Whisper once: concurrent cold starts each try to load/download the model and most fail
  # (HyperFrames' audio engine documents this). One short silent clip downloads it first.
  ffmpeg -v error -y -f lavfi -i anullsrc=r=16000:cl=mono -t 1 "$RUNNER_TEMP/warm.wav"
  hf transcribe "$RUNNER_TEMP/warm.wav" --model "$model" --dir "$RUNNER_TEMP/warm" >/dev/null 2>&1 || true
  export HYPERFRAMES_TTS_CONCURRENCY=2
  voice() {
    python3 "$EXPL/voice_request.py" .
    hf --script "$AUDIO" --request ./audio_request.json --hyperframes . --out ./audio_meta.json --only tts >/dev/null 2>voice.err || { tail -5 voice.err; return 1; }
  }
  words_ok() { python3 -c "import json,sys;m=json.load(open('audio_meta.json'));sys.exit(0 if all(v.get('words') for v in m.get('voices',[])) else 1)"; }
  if [ ! -f audio_meta.json ] || [ "${REVOICE:-0}" = 1 ]; then
    voice
    if ! words_ok; then echo "some word timings empty, retrying voice once (model now cached)"; voice; fi
  fi
  python3 - <<'EOF'
import json, sys
m = json.load(open("audio_meta.json")); p = json.load(open("project.json"))
need = {s["id"] for s in p["scenes"] if s.get("say")}
have = {v["id"]: v for v in m.get("voices", [])}
bad = [i for i in need if i not in have or not have[i].get("duration_s")]
if bad: sys.exit(f"voice failed for {len(bad)} scene(s)")
nowords = [i for i in need if not have[i].get("words")]
if nowords and p.get("captions", True):
    sys.exit(f"no word timings for {len(nowords)} scene(s): transcription failed, refusing to guess caption timing")
print(f"voice ok: {len(need)} scenes, {sum(have[i]['duration_s'] for i in need):.1f}s")
EOF
else
  echo "no narration"
fi
echo "::endgroup::"

echo "::group::assemble + check"
[ "$kind" = explainer ] && python3 "$EXPL/assemble.py" .
hf check --json > out/check.json 2>/dev/null || true
python3 - <<'EOF'
import json, sys
d = json.load(open("out/check.json"))
errs = sum((d.get(k) or {}).get("errorCount", 0) for k in ("lint", "runtime", "layout", "contrast", "craft", "audio"))
warns = sum((d.get(k) or {}).get("warningCount", 0) for k in ("lint", "runtime", "layout", "contrast", "craft", "audio"))
print(f"check: {errs} errors, {warns} warnings")
if errs: sys.exit("check failed")
EOF
echo "::endgroup::"

echo "::group::render"
fmt=$(python3 -c "import json;print(json.load(open('project.json')).get('output','mp4'))")
hf render . -o out/raw.mp4 -q delivery --workers auto >/dev/null 2>out/render.log || { grep -E "failedStage|stalled" out/render.log | tail -3; exit 1; }
# speech loudness for socials and players (-16 LUFS, peaks under -1.5 dBTP), AAC, video untouched
ffmpeg -v error -y -i out/raw.mp4 -c:v copy -af loudnorm=I=-16:TP=-1.5:LRA=11 -c:a aac -b:a 192k -movflags +faststart out/final.mp4
rm -f out/raw.mp4
if [ "$fmt" = hls ] || [ "$fmt" = both ]; then
  hf render . -o out/hls --format hls --hls-segment-seconds 4 -q delivery >/dev/null 2>>out/render.log
fi
echo "::endgroup::"

echo "::group::preview"
dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 out/final.mp4)
ffmpeg -v error -y -i out/final.mp4 -vf "scale=-2:480" -c:v libx264 -preset veryfast -crf 30 -c:a aac -b:a 96k -movflags +faststart out/preview.mp4
# critic sheet: one frame per scene (its middle) when timeline.json exists, else 12 even frames
python3 - "$dur" <<'PY'
import json, os, subprocess, sys
dur = float(sys.argv[1])
if os.path.exists("timeline.json"):
    times = [round((s["start"] + s["end"]) / 2, 2) for s in json.load(open("timeline.json"))["scenes"]]
else:
    times = [round(dur * (i + 0.5) / 12, 2) for i in range(12)]
os.makedirs("out/cs", exist_ok=True)
for i, t in enumerate(times):
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-ss", str(t), "-i", "out/final.mp4", "-frames:v", "1",
                    "-vf", f"scale=480:-2,drawtext=text='{t}s':x=10:y=10:fontcolor=white:fontsize=18:box=1:boxcolor=black@0.6",
                    f"out/cs/{i:02d}.png"], check=False)
cols = 4 if len(times) > 6 else 3
rows = -(-len(times) // cols)
subprocess.run(["ffmpeg", "-v", "error", "-y", "-framerate", "1", "-i", "out/cs/%02d.png",
                "-vf", f"tile={cols}x{rows}:padding=6:color=0x1b1b1b", "-frames:v", "1", "out/contact.jpg"], check=True)
PY
rm -rf out/cs
# pacing (claude-video-2's check): dead gaps over 1 s and flashes under 0.3 s. Reported, not fatal.
PACING=fail
if python3 "$MODES/styles/scripts/pacing_check.py" out/final.mp4 --max-gap 1.5 --end-hold 2 >/dev/null 2>&1; then PACING=pass; fi
rm -f out/final-contact.jpg
# music credit (Openverse CC BY needs it in the description); "code bed" when music was generated
if ls assets/music/*.LICENSE.txt >/dev/null 2>&1; then cat assets/music/*.LICENSE.txt > out/music-credit.txt
elif [ -f assets/music/bed.wav ]; then echo "music: generated in code (music_bed.py), no credit needed" > out/music-credit.txt; fi
echo "pacing: $PACING"
python3 - "$dur" "$PACING" <<'EOF'
import json, os, sys
r = {"duration_s": round(float(sys.argv[1]), 2),
     "final_bytes": os.path.getsize("out/final.mp4"),
     "check": "passed", "pacing": sys.argv[2]}
if os.path.exists("out/final-pacing.json"):
    r["pacing_detail"] = json.load(open("out/final-pacing.json"))
json.dump(r, open("out/report.json", "w"), indent=1)
print(f"rendered {r['duration_s']}s, {r['final_bytes'] // 1024} KB")
EOF
echo "::endgroup::"
