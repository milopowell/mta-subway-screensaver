#!/bin/zsh
# The full check: one command that runs every test of the map's drawing and of how the trains move, and compares the results
# with the last saved ones, so a change can't quietly make either worse.
#
#   zsh tools/check.sh              run the checks; fails if any count of problems went up
#   zsh tools/check.sh --update     run them and save the results as the new reference (after checking a change is good)
#
# One step at a time (what the Subway Tests app uses, so every test is defined here and nowhere else):
#   zsh tools/check.sh --build      only build the screensaver, the preview app and the sandbox
#   zsh tools/check.sh --list       the names of the checks compared with the reference
#   zsh tools/check.sh --only NAME  run one, without building: one of those names, or
#         saver      the built screensaver, loaded as macOS does: CPU use, stopping, the Options sheet (tools/test_saver.swift)
#         memory     the same, kept running for 30 minutes to watch its memory
#         offline    a picture of the view as it starts without internet, on the timetable's trains
#         sandbox    the sandbox's pretend trains, against their timetable
#         live       a minute of live trains, each move checked
#         timing     five minutes of live trains: each dot's arrival against the real train's
#         notebook   the same live trains placed by the notebook (Python) and by the app (Swift)
#     These aren't compared with the reference: each prints PASS, WARN (worth a look) or FAIL for what it checked.
#
# What the full check runs (the preview app, built in Release first), several at a time:
#   1. the map itself, dark and light, against the MTA's own PDF (--drawing-audit: every line in place, whole, and its color);
#   2. for every line: the line runs (--line-runs: one train along every stop pattern, each move checked), where each
#      train stands (--station-audit), its path against the finished map picture, dark and light (--pixel-audit), and the
#      dots as Core Animation really draws them across every crossing (--film-audit);
#   3. for each recording in data/recordings/ (made with tools/record_feeds.sh): the recording replayed through the
#      app's motion (--replay), and through the time-lapse (--replay --time-lapse), each move checked.
# Results go in data/check/latest/ (the counts as JSON, the reports as text); the reference is data/check/reference/.
# Both stay out of the repository, like the recordings and the map: they depend on the MTA's data.

cd "$(dirname "$0")/.." || exit 1
latest=data/check/latest
reference=data/check/reference
products=swift/build/DerivedData/Build/Products/Release
app=$products/SubwayPreview.app/Contents/MacOS/SubwayPreview

fail() {
    print -u2 -P "\n%BCheck stopped:%b $1"
    exit 1
}

build() {  # build <scheme>: in Release; its messages go to standard output
    (cd swift && exec xcodebuild -project SubwaySaver.xcodeproj -scheme $1 -configuration Release \
        -destination 'platform=macOS' -derivedDataPath build/DerivedData -clonedSourcePackagesDirPath build/SourcePackages \
        build -quiet) &
    local pid=$!
    trap "kill $pid 2>/dev/null; exit 143" TERM  # stopping this script stops the build too
    wait $pid
}

# The checks compared with the reference, and the preview app's options for each.
recordings=(data/recordings/*(N/:t))
checks=(drawing-dark drawing-light line-runs stations map-dark map-light drawn)
options() {  # options <name>: sets `reply`
    case $1 in
        drawing-dark)  reply=(--drawing-audit data/subway_diagram.pdf) ;;
        drawing-light) reply=(--drawing-audit data/subway_diagram.pdf --light) ;;
        line-runs)     reply=(--line-runs) ;;
        stations)      reply=(--station-audit) ;;
        map-dark)      reply=(--pixel-audit) ;;
        map-light)     reply=(--pixel-audit --light) ;;
        drawn)         reply=(--film-audit) ;;
        *.time-lapse)  reply=(--replay data/recordings/${1%.time-lapse} --time-lapse) ;;
        *)             reply=(--replay data/recordings/$1) ;;
    esac
}

# ---- One step at a time ----
case $1 in
    --list)
        print -l $checks
        for rec in $recordings; do print -l $rec $rec.time-lapse; done
        exit 0 ;;
    --build)
        mkdir -p $latest
        for scheme in SubwaySaver SubwayPreview SubwaySandbox; do
            print "Building $scheme"
            build $scheme 2>&1 || exit 1
        done >$latest/build.txt 2>&1
        exit 0 ;;
    --only)
        name=$2
        [[ -n $name && $name != */* ]] || fail "--only needs the name of a test (see --list)."
        mkdir -p $latest
        rm -f "${latest:?}"/"${name:?}".json  # an earlier run's counts, so they can't pass for this one's
        exec >$latest/$name.txt 2>&1  # the report: everything the test prints
        [[ -x $app ]] || { print "The preview app isn't built yet: zsh tools/check.sh --build"; exit 1; }
        # `exec` below: the test takes this script's place, so stopping one stops the other.
        case $name in
            saver|memory)
                tester=swift/build/test_saver
                [[ $tester -nt tools/test_saver.swift ]] || swiftc -O tools/test_saver.swift -o $tester || exit 1
                [[ $name == memory ]] && soak=(--soak 1800) || soak=()
                exec $tester $products/SubwaySaver.saver $latest/$name $soak ;;
            offline)  exec $app --snapshot $latest/offline.png --offline --layout closeUp ;;
            sandbox)  exec $products/SubwaySandbox.app/Contents/MacOS/SubwaySandbox --check ;;
            live)     exec $app --path-audit --seconds 60 ;;
            timing)   exec $app --timing-report --seconds 180 ;;
            notebook)
                python=.venv/bin/python  # the one tools/setup.sh makes
                [[ -x $python ]] || python=~/anaconda3/bin/python
                [[ -x $python ]] || { print "SKIP: the notebook's Python isn't set up on this Mac (tools/setup.sh does it)"; exit 0; }
                exec $python -W ignore tools/compare_swift_python.py $latest/notebook-feeds $app ;;
            *)
                options $name
                exec $app $reply --json $latest/$name.json ;;
        esac ;;
esac

update=false
[[ "$1" == "--update" ]] && update=true
rm -rf "${latest:?}"
mkdir -p $latest $reference

# ---- 1. Build ----
print -P "%B==> Building the preview app%b"
build SubwayPreview >$latest/build.log 2>&1 || { tail -15 $latest/build.log >&2; fail "the build failed (all of it is in $latest/build.log)."; }

# ---- 2. The checks, side by side ----
names=()
start() {  # start <name>: runs it in the background, its report in <name>.txt, counts in <name>.json
    names+=($1)
    options $1
    $app $reply --json $latest/$1.json >$latest/$1.txt 2>&1 &
}
print -P "%B==> The map against the MTA's, and every line: runs, stations, crossings on the map (dark and light) and as drawn%b"
for name in $checks; do start $name; done
wait
(( ${#recordings} )) || print "No recordings in data/recordings/ (make one with: zsh tools/record_feeds.sh 60)"
for rec in $recordings; do
    print -P "%B==> Replaying $rec%b"
    start $rec
    start $rec.time-lapse
    (( ${#jobstates} >= 6 )) && wait  # a few at a time
done
wait
for name in $names; do
    [[ -s $latest/$name.json ]] || fail "$name stopped before it finished (see $latest/$name.txt)."
done

# ---- 3. Compare with the reference ----
if $update; then
    cp $latest/*.json $reference/
    print -P "\n%BSaved%b these results as the reference ($reference)."
    exit 0
fi
python3 - $latest $reference <<'EOF'
import json, sys
from pathlib import Path

latest, reference = Path(sys.argv[1]), Path(sys.argv[2])
worse = False
for now_file in sorted(latest.glob("*.json")):
    now = json.loads(now_file.read_text())
    saved_file = reference / now_file.name
    saved = json.loads(saved_file.read_text()) if saved_file.exists() else None
    print(f"\n{now_file.stem}" + ("" if saved else "  (new: no reference yet)"))
    for kind, count in sorted(now.items()):
        # Glides, runs and the like are how much was checked, not problems.
        if kind in ("glides", "runs", "stops", "line pixels"):
            print(f"  {kind:28} {count}")
            continue
        before = saved.get(kind) if saved else None
        mark = ""
        if before is not None and count > before:
            mark, worse = f"   WORSE (was {before})", True
        elif before is not None and count < before:
            mark = f"   better (was {before})"
        print(f"  {kind:28} {count}{mark}")
print()
if worse:
    print("Some counts went up: see the reports in", latest, "(the .txt files list each problem).")
    sys.exit(1)
print("No count went up. If this change is good, save it as the reference: zsh tools/check.sh --update")
EOF
