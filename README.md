# MTA Subway Screensaver

A Mac screensaver that shows where New York City's subway trains are right now, drawn on the MTA's own map.

Moving trains are white dots. A train waiting at a station lights up as its route's symbol, with a point on the side it will leave from. The map is zoomed in on the stations you choose, and their next trains and service alerts are listed in the corner.

## Install

You need macOS 14 or later and Xcode 16 or later, which is free in the Mac App Store. Open Xcode once before you start so it can finish installing.

```bash
git clone https://github.com/milopowell/mta-subway-screensaver.git
cd mta-subway-screensaver
zsh tools/setup.sh
```

The first run takes about 10 minutes. It downloads the MTA's map and timetable, builds the screensaver on your Mac, and opens System Settings. Choose **Subway**, then click **Options…** to pick up to four stations and change how it looks.

To update later, run this in the same folder:

```bash
git pull && zsh tools/setup.sh
```

The current timetable ends on May 15, 2027. The screensaver shows a reminder two weeks before that, and running `setup.sh` again gets the new one.

## How it works

The MTA doesn't publish where its trains are, only when each one should reach its next stops. The screensaver works out each train's position from those times and the timetable, so the dots are estimates.

There are two parts:

1. A Python notebook, `subway_pipeline.ipynb`, reads the MTA's map and timetable. It finds every station on the map, traces the track between them, and saves the result in `export/`. It only needs to run again when the map or timetable changes.
2. A Swift app, in `swift/`, reads those files, downloads the live train times every 30 seconds, and moves the trains.

At their real speed, trains would barely seem to move on the map. So a dot waits at its station, then travels faster than the real train and arrives when the MTA says it will. In a test in December 2026, the typical dot reached a station about 5 seconds after the real train.

If your internet or one of the MTA's feeds goes down, those lines run on the timetable until live data comes back.

## Working on the code

`zsh tools/setup.sh --apps` also installs three apps:

- **Subway Preview** shows the map in a normal window.
- **Subway Sandbox** lets you send pretend trains along any line.
- **Subway Tests** runs the project's tests and shows the results.

After changing the Swift code, run `zsh tools/install_saver.sh` to reinstall the screensaver or `zsh tools/install_apps.sh` to reinstall the apps. After changing the notebook or `mtamap/`, run `zsh tools/setup.sh`.

| Folder | What's in it |
|---|---|
| `mtamap/` | Reads the MTA's map PDF, redraws it, and matches stations to it |
| `swift/` | The screensaver and the apps ([more about the code](swift/README.md)) |
| `tools/` | Scripts to install, test and record live trains |
| `data/`, `export/` | Downloads and generated files, not in the repository |

`zsh tools/check.sh` tests every line and compares the results with the last ones you saved. Add `--update` to save new ones. `zsh tools/record_feeds.sh 60` records an hour of live trains, which later checks will replay.

The rules for placing a train are written twice, in the notebook and in `swift/Shared/Locator.swift`. If you change one, change the other. Subway Tests checks that they agree.

Notebooks are committed without their output, because it contains the MTA's map. Set that up once before you commit:

```bash
git config filter.strip-notebook-outputs.clean "$PWD/.venv/bin/jupyter nbconvert --ClearOutputPreprocessor.enabled=True --to=notebook --stdin --stdout --log-level=ERROR"
git config filter.strip-notebook-outputs.smudge cat
```

## Known issues

- Sometimes **Options…** does nothing when you click it. Quit System Settings (Command-Q) and open it again.
- With two displays, both show the same part of the map.
- Now and then a train jumps or fades to a new spot, usually because the MTA's data for it changed suddenly.

## Data

- [MTA live train times and service alerts](https://api.mta.info/)
- [MTA timetable](https://rrgtfsfeeds.s3.amazonaws.com/gtfs_subway.zip)
- [MTA subway map](https://www.mta.info/map/5256)
- [MTA station list](https://data.ny.gov/Transportation/MTA-Subway-Stations/39hk-dx4f)

None of them needs an account or a key.

## Sharing

The map is the MTA's artwork and can't be reproduced without its written permission. This repository contains only code, and each person builds their own copy for personal use. Please share the code, not a built screensaver.

This is a personal project and isn't affiliated with the MTA.
