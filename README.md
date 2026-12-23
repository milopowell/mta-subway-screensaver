# MTA Subway Screensaver

A macOS screensaver that shows every New York City subway train live. The trains are drawn on a copy of the official MTA subway map, either recolored for a black background (dark navy water, dark green parks) or in the paper map's own colors, with automatic switching between the two. Each moving train is a white dot that glides along the track between stations and slips under the lines that pass over it; a train waiting at a station lights up the station's circle as its route's bullet, pointing the way it will leave. The screensaver shows a magnified section of the map centered on your home stations, with a next-train board on glass in one corner. Lines without live data (no internet, or one of the MTA's feeds down) run from the MTA timetable instead, at real speed, and hand over to the live trains when data returns.

There are no pictures here, since every view of the app shows the MTA map, which stays out of the repository (see "Permissions and sharing"). Build it to see it.

The project has two halves:

- **A Python pipeline**, run in Jupyter: `subway_pipeline.ipynb`. It downloads the MTA schedule and map, works out the track geometry, matches every station to its place on the official map, and exports four files: the map as two PDFs (dark and light), a network description (JSON) and the timetable (JSON), which runs lines that have no live data.
- **A native Swift app**, in `swift/`. It reads those files, downloads the live train feeds every 30 seconds, and animates the trains. It builds three things from the same code: the `.saver` screensaver, a preview app for development, and a sandbox app for sending trains by hand. A fourth, small app, Subway Tests, runs all of the project's tests and shows how they went.

The Python side does the heavy, once-in-a-while work. The Swift side does only what has to happen live, so the screensaver uses about 1% of one CPU core (macOS uses more than that to draw it: see [known limitations](#known-limitations-and-risks), item 3).


## Current status

| Milestone | State |
|---|---|
| M1. The map full screen on black | Done |
| M2. Live trains as dots, placed identically to the notebook | Done (754 of 754 trips match the notebook, 0.0000 map units apart) |
| M4 (brought forward). Split and close-up layouts, home-station picker, next-train board, smooth motion | Done |
| M3. Installable screensaver: System Settings, Options sheet, clean stop | Done (demo installed 28 October 2026) |
| Light mode | Done: Dark, Light, Match the Mac, or Light by day (29 October 2026) |
| Waiting trains as route bullets | Done: pointing the way they leave, breathing, also at the end of the line (30–31 October 2026) |
| Scheduled service without live data | Done: from the start, after an outage, or for one feed; hands over to live trains when data returns (31 October 2026) |
| Later | Windows version; iPhone and iPad (see below) |



## How it works

```
                ONCE IN A WHILE (Python, Jupyter)                               LIVE (Swift, every second)
 ┌──────────────────────────────────────────────────────────────┐   ┌────────────────────────────────────────────────┐
 │                                                              │   │                                                │
 │  MTA static schedule (GTFS zip) ──┐                          │   │  MTA live feeds (8 × GTFS-Realtime)            │
 │                                   ├─► §2 schedule            │   │        │  every 30 s                           │
 │  data.ny.gov station list ────────┤   §3 track geometry      │   │        ▼                                       │
 │                                   │   §4 official map match  │   │   FeedClient ──► FeedCache ──► live trips ─┐   │
 │  Official MTA map (vector PDF) ───┘   §5–7 checks + views    │   │                                            │   │
 │                                            │                 │   │   Schedule ──► trains for the lines ───────┤   │
 │                                            ▼                 │   │                without live data           │   │
 │                                        §8 export             │   │                                            │   │
 │                                            │                 │   │   Locator ──► where each train is ◄────────┘   │
 │        ┌───────────────────────────────────┘                 │   │        │                                       │
 │        ▼                                                     │   │        ▼                                       │
 │  export/map_black.pdf ─┬─► the map (MapDocument)             │   │   MotionPlanner ──► glide / stand / fade       │
 │  export/map_light.pdf ─┘                                     │   │        │                                       │
 │  export/network.json ────► stations, tracks,                 │   │        ▼                                       │
 │                            stop patterns (Locator)           │   │   TrainLayers ──► dots and route bullets,      │
 │  export/schedule.json ───► the timetable (Schedule)          │   │                   on the map (MapDocument)     │
 │                                                              │   │   NextTrains  ──► the arrival board            │
 └──────────────────────────────────────────────────────────────┘   └────────────────────────────────────────────────┘
```

The four exported files are the only contract between the halves. The Swift app never reads the schedule zip or the original map; everything it needs is in `export/`, copied into each app and the screensaver when they're built.

### Placing a train

The live feeds do not give train positions (there is no GPS). Each trip lists only the stops it has not reached yet, with predicted times. To place a train, the program:

1. Drops trips whose data is more than 5 minutes old.
2. Finds the stop the train last left. It matches the upcoming stops against the route's known stopping patterns.
3. Works out how far through the current hop the train is. It uses the predicted arrival time and the scheduled time for that hop.
4. Puts the dot that far along the track drawn on the official map.

Trains waiting at a terminal are shown parked if they leave within 10 minutes (as their route's bullet, pointing the way they will leave; see below), and hidden otherwise. These rules live in the notebook (§6 `locate`, §8 `locate_from_export`). They are ported exactly to Swift (`Locator.locate`). `tools/compare_swift_python.py` checks the two agree.

### Smooth motion

Real trains move very slowly at map scale: a typical hop is about 37 map units in 90 seconds, under one screen point per second. Moving every dot to its exact position once a second therefore looks frozen. `MotionPlanner` trades a little positional accuracy for motion you can see:

```
                    time to leave (arrive on time at cruise speed)
   ┌──────────────┐ ─────────────────────────────────────────────► ┌──────────────┐
   │ STANDING     │                                                │ TRAVELING    │
   │ route bullet,│ ◄───────────────────────────────────────────── │ white dot,   │
   │ pointing the │          glide finished: at the station        │ soft glow    │
   │ way it leaves│                                                └──────────────┘
   └──────────────┘                                                       ▲
           │   ▲                                                          │
  data says│   │ data says the train is behind us: keep waiting           │
  we are   │   │                                                          │
  behind   └───┼──────────────────────────────────────────────────────────┘
               │   leave now; glide faster (up to the catch-up speed), one hop at a time
               │
     data says the train is somewhere unconnected (a reroute, a reassigned trip):
     fade out, fade in at the new place
```

- Each hop is one continuous Core Animation glide along the track. It eases out of the station and into the next one, and is never interrupted halfway.
- Trains glide at about 1.5 map units per second, roughly four times real speed, so a typical hop takes about 25 seconds. A train leaves its station at the moment that makes it arrive at the predicted time, so the extra speed becomes extra waiting at stations.
- Dots never jump backwards. When fresh data disagrees with the animation, a train that is ahead waits longer, and a train that is behind catches up hop by hop. Corrections (catching up, fading to a new place, moving a parked dot, fading out a train that left the data) each wait a delay of up to 12 seconds, fixed per train, so they trickle out after each download instead of all happening at once every 30 seconds.
- A standing train moves elsewhere only once the data has put it there for 40 seconds, longer than one download (`settleSeconds` in `MotionPlanner`). The MTA's data for a parked or loosely tracked train sometimes alternates between two neighboring stations from one download to the next, and following each change made the train shuttle sideways between them.
- Only small moves within one station (up to 15 points, between the circles of a complex) slide in a straight line. Anything further fades out and back in, so no dot cuts across the map off its line.
- The feed sometimes reports a train standing at a station its trip has already dropped from the stops ahead, as it leaves. Such a train is treated as leaving that station for the first stop listed, so it glides along the track. Before, it had no timeline and was moved straight to that station, sometimes interrupting a glide.
- A train that finishes its run while its dot stands a few stops short of the end glides on, hop by hop, instead of jumping to the end.
- Measured over 5 minutes of live trains on 31 October 2026 (`--path-audit`), these changes brought fades from 93 to 29 and position jumps from 51 to 3, with no glide off the drawn track. No standing train slid across the map; 11 had before.
- On live data, about 80 trains are gliding at any moment, and the median hop takes 27 seconds (95 seconds of live data, 28 October 2026).
- A moving train is a white dot with a soft glow. A train parked at the end of its line, about to start a run, shows the same bullet as a waiting train, pointing back down the line it will leave on. A train that has just finished its run, whose next trip isn't known yet, shows a bullet without a point. On a small map, parked trains are smaller, darker dots. Size and color change together over 0.4 seconds.
- A train standing at a station lights up the station's circle as its route's bullet: the colored circle with the letter (a diamond for the 6, 7 and F express), in a thin white ring, like the signs in the stations. The ring comes to a point on the side the train will leave by, aimed along the track toward its next stop; trains waiting in both directions give it a point on each side, and a train whose next stop isn't known keeps a plain bullet. Each bullet image is drawn once per route and direction (in 5° steps) and reused, so this costs no more than a dot (measured on 30 October 2026: WindowServer unchanged at about 45%). The bullets breathe every 3.6 seconds, all in step: each swells by 7% and fades slightly (to 85%, so it never gets very see-through), then settles back. The images are drawn 10% sharper than the screen needs, so they stay crisp at the top of a breath. A breath only scales the finished image and changes how strongly it is blended in, at about 12 frames a second, so it stays cheap. Measured on 31 October 2026, alternating with an identical build that doesn't breathe: WindowServer 40–43% either way, within the noise; the app 2.1–2.3% against 2.0–2.1%. The swell and fade then measured within the noise of the earlier fade to 55%: WindowServer 41% against 40%, the app 2.1% either way. Breathing is off in the time-lapse, and when the Mac's Accessibility setting "Reduce motion" is on (it follows changes to that setting at once); trains still glide between stations, since that motion is what the screensaver shows. Several trains at one stop light the same bullet. On a small map (the whole map), where circles are only a few points wide, a standing train is a small gray dot instead. Earlier tries (countdown rings, pulsing halos) were dropped: anything animating at hundreds of stations at once added 20 to 35% to WindowServer, and static arrows didn't look right.

### Time-lapse

The time-lapse is a testing tool. (It was the backup for when live data is unavailable until the timetable took that over; it still is for an export made before `schedule.json` existed.) `TripHistory` records, from every download, when each train reached and left each station (the same method as the timing report below), keeping each trip's stations in order and its times consistent. `TimeLapse` replays the last 30 minutes at 20 times speed: half an hour plays in 90 seconds, then the loop restarts. Every time is known, so each hop is one glide lasting the real hop time divided by 20.

For testing, Debug > Force Time-lapse (Option-Command-T) or the `--time-lapse` launch option turns it on regardless; add `--time-lapse-after 60` to start it after one minute of history instead of five.

At 20 times speed there are dozens of stops and starts every second, so the time-lapse uses simpler motion: dots change between moving and stopped instantly instead of over 0.4 s, and glides (about 3 s each) skip the overpass masks. Measured on 29 October 2026, this brought the app from 6–13% of one core during the time-lapse to 2–4%, about the same as live motion. WindowServer (which draws every app's animations) stayed at about 45% whether the time-lapse or live motion was running (with the preview app's own live window also open), so the time-lapse adds little to it.

### When a download fails

`FeedCache` (in `FeedClient.swift`) keeps the last good download of each feed. A feed counts as failed on a network error, an HTTP error, unreadable data, or an empty response. When a feed fails, its trains keep following their last predictions instead of vanishing. Held data is dropped once it is 5 minutes old (the stale limit). The app retries after 10 seconds instead of 30, and waits twice as long after each further failed round: up to 30 seconds while some feeds still work, and up to 2 minutes when none do. So a Mac without internet, or many Macs during an MTA outage, don't keep asking every few seconds; the timetable runs the lines meanwhile. Every request names the app (`User-Agent: SubwayScreensaver/1.0`, with the project's address), so the MTA can tell where the traffic comes from.

### Service alerts

The next-train board lists the MTA's service alerts for each home station's lines, under the station's name: a small yellow warning sign, then the alert's main message with route names drawn as small route symbols, as on the MTA's own notices ("Downtown (1) skips 125 St"). An alert is listed when it's active now and either names that station (or another part of its complex) for one of its routes, or is about a whole line that serves the station at this time of day ("(F) trains are disrupted and rerouted in Brooklyn"). What serves it now comes from the timetable (the routes scheduled to stop there within half an hour, looked up every 5 minutes) and the trains due there in the next half hour. A line counts for another 15 minutes after that, so an alert doesn't blink on and off as single trains come and go. So 79 St, which the 2 serves only late at night, doesn't list a daytime delay on the 2 in the Bronx, while a suspended line, still in the timetable, is listed. Alerts naming the station come first. 

A station's alerts always take one line, however many there are and however long (the MTA's longest run to about 160 characters). If they fit, the line stands still; otherwise it moves (`AlertTicker`): it stands still for three seconds, slides through every alert once at an easy reading pace, rests for 30 seconds at the start of the text, and slides again, so nothing is ever cut short. All the stations' lines slide together and rest together, because while any text moves macOS redraws the whole screen 60 times a second. If the board is too tall with those lines, it lists one train fewer each way. (A window too small even for that, such as a 1280 × 800 one in the split layout with four stations, leaves the alerts out rather than the trains.) The text is drawn once and moved by Core Animation, like the trains' glides, so it costs the app nothing while it moves. With the Mac's **Reduce motion** setting it steps along a page at a time instead of sliding. A snapshot shows only the start of the line, ending in "…".

Alerts can be turned off: **Show service alerts** in the screensaver's Options sheet, or **View > Show Service Alerts** in the preview app (`--no-alerts` in a snapshot). Turned off, the board leaves them out and the alerts feed isn't downloaded at all.

`FeedHub` downloads the alerts feed (`FeedClient.fetchAlerts`, read by `ServiceAlert` in `swift/Shared/ServiceAlerts.swift`) every 5 minutes, after handing the train feeds to the views (so a slow alerts download never delays the trains), since alerts change slowly and the feed is large. After a failed try it tries again a minute later, and it keeps the last good alerts for up to 30 minutes. The board grows to fit them. In the close-up only the board is resized; in the split layout, the whole view is laid out again. In snapshots, `--live` fetches the alerts too.

### Rain and snow

When it's raining or snowing in New York, it falls over the map too: faint streaks or flakes above the map and under the trains, so a train or its bullet is never covered. There are three amounts of each, light to heavy, and sleet shows some of both. It takes 3 seconds to come and go. With the Mac's **Reduce motion** setting nothing falls.

- **Where it comes from.** The National Weather Service's station report for LaGuardia Airport, which comes every 5 minutes, or Central Park's hourly one when LaGuardia has none (`Weather.swift`). `FeedHub` downloads it every 10 minutes, on its own, so a slow weather service never holds up the trains. The report is read as data, not from its wording: rain, drizzle, snow, sleet and "unknown precipitation" (snow at 1 °C or colder, else rain) count; fog, showers somewhere nearby and snow blown off the ground don't. Reports can take half an hour to be published, so the map can be a little behind the window. A report over 90 minutes old isn't used, and if none can be had for an hour, nothing falls.
- **How it's drawn** (`WeatherLayer.swift`). Three sheets, the nearer ones larger and faster, each a small picture repeated over the map and drawn once. Core Animation slides them, tilted a little for the wind, by exactly the distance after which the pattern repeats, so there's no seam. The next-train board isn't covered.

Turn it off with **Weather** in the screensaver's Options sheet, or **View > Show Rain and Snow** in the preview app; the weather isn't downloaded then. To see it on a dry day, pick a kind in the preview app's **Debug > Weather** menu, or add `--weather snow` to a snapshot.

### Scheduled service

A feed with no data left (failed, with nothing held, or held for over 5 minutes) runs from the MTA timetable instead. This happens to every feed when the screensaver starts without internet. `export/schedule.json` (§8 of the notebook, about 1.2 MB) holds the whole timetable compactly: trips that share a route, stops and running times are one group, listed by start time, plus the weekday, Saturday and Sunday calendars and holidays. `Schedule` (in `swift/Shared/Schedule.swift`) describes every train that should be running now as the live feed would describe it: the stops still ahead with their times, standing at a platform or heading for the next one. The motion planner, the map and the next-train board then treat it exactly like a live train. A date outside the timetable's dates (before it starts, or after it runs out) uses the timetable for the same day of the week. Times count from noon minus 12 hours, as GTFS defines them, so they stay right on the days the clocks change. The scheduled trains are rebuilt every 15 seconds rather than every second. Building the trains every second is cheap: measured on 31 October 2026, the preview app used 2.4–2.7% of one core with every line scheduled against 2.1% live, and WindowServer was unchanged (38–42%).

The corner note says which lines are scheduled: "Scheduled service on A C E S · live data unavailable" when some feeds are down, or "Live data unavailable since 14:20 · scheduled service" when all are.

Handing over when data returns: each trip keeps the MTA's trip code (start time, route, direction, as in `083100_A..N`), which the live feed uses too, and the motion planner keys trains by it (`Trip.identity`). So a live train takes over its scheduled twin's dot. It continues from there like any correction: it waits if the timetable ran ahead, catches up along the track if it ran behind, and fades across only if it is somewhere else entirely. Scheduled trains with no live twin (a canceled run) fade out, and live trains the timetable didn't have fade in. `--handoff-report` measures this. On 31 October 2026, 241 of 347 scheduled trains had a live twin: 232 carried on as it (29 by catching up) and 9 faded across. That day's live trains ran on the previous schedule while the exported timetable started the next day, so on an ordinary day more trains match.


### Track paths

Each hop is drawn along the route's colored line on the official map. The PDF draws each color in several pieces (109 in all), so `mtamap.match.TrackNetwork` joins them: ends that touch, and ends that point straight at each other across a gap (where a line passes under a station's label box). A hop is the shortest route through that network between the two stations' circles. §8 exports every hop's path (`hop_paths` in network.json) so the app draws exactly the same tracks. A route that stops at a station where the map has no circle for it (the Q at 49 St, where it stops only at night) stands beside the station on the track it runs on (`OfficialMap.through_point`: the point nearest the station on the track between its stops before and after, where at a neighbor without its own circle it uses the circle of a line making the same hop, as the late-night N does on the R's at Jay St-MetroTech; and a circle on that very track within 15 map units, such as the R's at DeKalb Av, is where it stops), not on another line's circle; otherwise its hop paths wander across to that line and back. With the fallbacks below for rerouted trains, every hop in the timetable follows drawn track.

A train rerouted onto another line's tracks (common at night and on weekends: the E through the 63 St tunnel, the F and D on the 8 Av line) can't follow its own colored line. It then follows the track of a route that normally runs between the two stations, or two such stretches through one station in between (an express skipping a stop). §8 exports these as `pair_paths`. Two more fallbacks keep weekend reroutes on the drawn track:
- **Another level of the same station.** When a rerouted train's stops name a level no track joins directly, it uses the track between other stations of the same two complexes. An example is a weekend A on the F's track, stopping at Broadway-Lafayette St and then at the 8 Av level of W 4 St, while the F's track reaches the 6 Av level.
- **Skipped stops on another line.** When a rerouted train skips stops on a line it doesn't normally run on, it follows the track of a line that stops at every station in between, joined hop by hop, for up to 6 stops. Examples are an E running express on the F's track from Parsons Blvd to Kew Gardens, and R and W trains on the D's West End line from 9 Av to 62 St.

With both, all 2,076 hops in the timetable follow drawn track (`--path-report`, 31 October 2026); 7 had been straight lines. On a night with several reroutes, `--path-audit` measured 1 glide in 366 off the drawn track.

Where the map draws one line over another (an overpass, such as the A/C/E and B/D/F/M over the 1/2/3 at Columbus Circle), trains on the lower line pass under it. §8 exports every route stroke in the map's drawing order (`route_strokes`: later strokes are on top, with each line's width including its black casing). Where a glide's path enters another line's band (within its half-width, black casing included), the train is under it if its own line is drawn earlier there (the 2/3 at Columbus Circle, overdrawn) or not drawn at all (the 1 there, which the map leaves out under the band and the track network bridges). Testing the band rather than the center line also catches a line drawn in two pieces that meet where the train passes (the orange B/D curve over the 1). A line the path follows for 8 map units or more is its own track, not a crossing. And a line only counts if the train really passes under it:

- the path crosses it (enters its band on one side and leaves on the other; a path that starts or ends inside a band, at a station under a line such as Eastern Pkwy under the Q, is judged from its first or last point there), or
- the train's own line has a gap there (away from stations, whose circles sit a little off the line), or
- the same line is crossed within 20 map units (a line drawn in pieces that meet where the train passes, such as the orange B/D lines over the 2/3 express at Columbus Circle: the path crosses one piece and brushes the next on its way out through the joint).

A line it merely runs beside, close enough to brush the edge of its band, doesn't count (the 4 and 5 in Brooklyn run right beside each other's green lines; before this rule they kept ducking under them). Where a line is drawn in several overlapping pieces, the train's own line counts as its topmost piece (the red 2/3 at Borough Hall, drawn over the 4/5 and the R).

Two test options check this across the whole map. `--overpass-audit` lists, for every hop, the lines ignored as only alongside. `--visibility-audit` walks every hop of every route one map unit at a time and compares where the app hides the train with where the map draws another line on top of it, from the map's drawing order alone (`--route R` for one route, `--png FILE` to mark disagreements on the map, `--json FILE` to export them). On 30 October 2026, after these fixes, wrongly hidden track was under 0.2% on every route and wrongly shown track under 1%; the remaining scheduled hops are off by 5 map units or less, almost all where a line meets a station's pill. The app then masks the dot inside that line's band, so it slips under the black border and comes out on the far side; `--overpasses ROUTE FROM TO` lists the bands a hop passes under.

### Line runs: every line, end to end

`--line-runs` sends one simulated train at a time along every stop pattern of every route (261 patterns: expresses, short runs, late-night locals and the rest), from its first station to its last, on the timetable, with a pretend download every 30 seconds. The app's own motion planner moves it, and every move its dot makes is checked:

- **order:** each glide is the pattern's next hop, with no station skipped or visited out of turn;
- **jumps and fades:** the dot never moves without gliding (including a glide cut short), never disappears before the run ends, and stands on its route's circle at each station;
- **track:** every glide follows a drawn line (its own, or the one it shares, such as the 4 to New Lots Av on the 3's line), not much longer than the distance between the stations, and never turning back on itself;
- **over and under:** where the app hides the dot matches where the map draws another line over its track, for 6 map units or more in a row (about a dot across);
- **timing:** no catch-ups, and every arrival within 20 seconds of the timetable.

It prints a table of problems per route and a numbered list of each distinct problem with how many trains a day it affects (`--route R` for one route, `--trace` for every glide of each run with a problem). `--png DIR` draws each route's glides on the map, solid where the dot shows and dashed where it's hidden under another line, with the problems ringed, plus a close-up of each problem. The sandbox runs the same checks on screen (see below).

The first run, on 13 November 2026, found these, now fixed:

- **Trains going backwards.** The feed gives only a train's stops ahead, so the planner guessed the stop it had just left from the route's busiest pattern. A 4 making late-night local stops at 116 St, heading for 125 St, was put on the express pattern from 86 St, and its dot ran back down the line to 86 St to "catch up" (the same for the late-night 2, the A, D, E, J and N). The planner now uses where the dot is: the stop before is the one in the pattern where the dot's station comes closest before the next stop (so a J express at Marcy Av runs straight to Myrtle Av, not through the local stations). And a catch-up hop only comes from a pattern going the train's way.
- **Jumps where a shorter pattern starts.** Some 5s begin at Bowling Green, so a 5 heading there from Borough Hall looked like a train waiting to start its run, and its dot jumped across the harbor (126 trains a day; the M at Delancey St and the W at Whitehall St the same). A dot already running the trip now carries on.
- **The 5 in the Bronx and the A to Rockaway Park** stepped sideways onto the neighboring line at every station: their own track there is hatched part-time track, which the notebook left out of the lines trains follow. §4 and §8 now include it (`route_strokes(…, patterns=True)`), for the track and for the drawing order, but not for the station matching.
- **Overshoots** where two pieces of a line overlap (the F at 4 Av-9 St, the Q at Canal St, the W at Queensboro Plaza): the joined track stepped back a few units. `mtamap.match.without_reversals` removes those steps.

Two more turned up in live data (`--path-audit`, which now gives the feed's state and the planner's reason for every jump):

- **Stops that aren't stations.** The feed sometimes lists a stop ID that isn't a station on the map (R60S between Queensboro Plaza and Lexington Av/59 St, R65N between Court St and Whitehall St) as a train's next stop. With it first, the train's hop couldn't be worked out, and a dot already at the next station was moved back to the last (by 223 and 207 map units). The timeline now skips such stops.
- **A vehicle report a stop behind.** An E standing at Forest Hills-71 Av, with Kew Gardens next, was taken to be coming from 75 Av (the busiest E pattern into Kew Gardens), so its dot, already at Kew Gardens, went back to 71 Av. Where the vehicle stands now settles it, as the dot's station does above.

Five minutes of live trains afterwards (948 glides) had no jumps, no sideways slides and no glide off the drawn track.

After those fixes 6 minor problems remained. The line-by-line check of 22 December (below) fixed them too: the line runs now find none.

### Every line checked against the picture

The line runs check the motion against the app's own idea of the map. On 22 December 2026 every line was checked against the finished pictures as well, and each of the 29 routes was looked at stop by stop. These checks came out of it, all part of `tools/check.sh`:

- **`--pixel-audit`** (`--light` for the light map) follows every hop over the finished map picture and compares the color under the dot with where the app hides it: hidden where the picture shows the train's own line on top, or showing where another line covers it.
- **`--film-audit`** has Core Animation draw the real dot at moments along every crossing, off screen, and reads the picture back: is the dot where the glide should have it, and is it covered just where the upper line's band is?
- **`--station-audit`** says for every stop of every route whether the train stands on a circle, on its own track, or on neither. `--png DIR` draws a sheet per route with the train's bullet at every stop. (The 5 stops it lists as "on nothing" are fine: a label's thin leader line or a passage is drawn over the track there.)

Those three follow the trains over our own drawing of the map, so they can't tell when the drawing itself is wrong. It was: thin cuts ran across some lines, most of them in Midtown (the R at 23 St, the yellow lines below 34 St, the B, F, M and E), and every check passed. A fourth check now compares the drawing with the MTA's PDF:

- **`--drawing-audit data/subway_diagram.pdf`** (`--light` for the light map) draws both maps at 6 pixels per map unit. Wherever the MTA's shows a route line's color, ours must show the same color, and the dark map may have nothing bright where the light one has open land. The striped part-time lines (we space the stripes ourselves) and the Staten Island Railway (printed see-through) are left out.

What they found, now fixed:

- **Cuts across lines.** The MTA draws each line in several pieces whose round ends overlap; we gave every piece square ends, which left a gap where two met at an angle. `mtamap/style.py` now uses each piece's own ends and corners, and trims square-ended separators slightly so they don't show through at the joints.
- **Stray marks on the dark map.** Three white patches were taken for station backgrounds and stayed white (the speck by the R at 28 St), and an airport and bus icon at LaGuardia was drawn twice.
- **Stations on the wrong circle.** Some neighbors had each other's circles, so trains rode back over the hop they'd just made (the 7 at 90 St, Junction Blvd and 103 St; the Staten Island Railway at St George and Tompkinsville). They're in `MAP_FIXES`, and `OfficialMap.out_of_order` now warns in §4 if a new map edition brings more.
- **Where a train stands without a circle of its own** (late nights, reroutes, an express making local stops): on its own line beside the station; if another line is drawn over that spot, on that line's circle (the late-night 2 at 50 St, on the 1's); otherwise on a circle lettered with its color.
- **Over and under.** A same-colored line where the train's own is missing is a junction, not an overpass, and nothing is hidden inside a station's pill.
- **Leaving and arriving.** A bullet turned into a dot by stretching one into the other, which flashed for a moment. They now fade into each other in place (`TrainLayers.crossFade`).
- **Bullets on striped track.** The points of the 6 and 7 express diamonds grow out of the diamond's edge, and on the light map a thin gray outline keeps the white ring and point visible against pale stripes.

### The motion check: recordings replayed

The line runs use a pretend feed, which is tidy; the real one isn't, and several bugs only showed up in live data. So real downloads can be recorded and replayed, and one command checks everything against the last good results:

```bash
zsh tools/record_feeds.sh 60      # record an hour of the live feeds into data/recordings/ (about 80 MB an hour)
zsh tools/check.sh                # build, then every line's checks and every recording replayed; fails if any count went up
zsh tools/check.sh --update       # after checking a change is good: save these results as the reference
```

`--replay DIR` plays a recording through the app's own motion, a tick a second with each download arriving when it was made (and the timetable for any line without data, as in the app), and `MotionAudit` checks every train's moves: jumps (including glides cut short), going back to a place the dot already stood, fading to another place, glides off every drawn line or turning back, and over and under against the drawing order. `--replay DIR --time-lapse` builds the history from the recording and checks the time-lapse's loop over it the same way. `--follow TRIP` prints what the feed said about a train each download, where the notebook's rule places it, and every command its dot got: the way to track a problem down. Recordings, results and the reference stay in `data/`, out of the repository. Late nights and weekends are worth recording, when trains run their odd patterns; and a recording of something that looked wrong can be kept, so the check replays it after every change.

The first recording (13 November 2026, midday) found these, now fixed:

- **Glides cut short at the end of a run:** a train later than its last prediction was stood at its last station at once, snapping the dot the rest of the way.
- **A train missing from one download:** the MTA sometimes leaves a train out of one download. Its dot was removed at once, then started again from the station the next download gave, behind where it had been (a G held at 4 Av-9 St, its dot already at 7 Av). A train now keeps its dot for 65 seconds, a little over two downloads (35 until 22 December, when a rush-hour recording showed trains missing from two in a row).
- **Stops that aren't stations, again:** under the East River the R's next stop is R60N for a couple of minutes, and the notebook's rule hides a train it can't place, so its dot faded out at Lexington Av/59 St and in at Queens Plaza. Motion now leaves such stops out of every trip (`Locator.onMap`).
- **Vehicle reports that lag behind:** a vehicle sometimes reports standing a station or more back from where its stops say it is (an E reported back at Canal St after Spring St; a D's report stuck at Bedford Park Blvd for minutes as its stops moved on). The dot, already ahead, was moved back. When the report can't be squared with the stops, the dot's own station settles it. And a dot standing on the track of the train's current hop (the E at Spring St, when the feed switched it to Canal St to W 4 St) carries on from there.
- **Two trains with one trip code:** a regular A and a supplementary one (067300_A..N55R and 067300_A..N20X002) shared a code, so the time-lapse merged their histories into one train zigzagging between them. One rule now keys both the motion and the history (`Trip.keys`): the trip whose ID sorts first keeps the code.

The whole 90-minute recording, a day of service changes (5 trains rerouted onto the 2/3 through 34 St-Penn Station and the Clark St tunnel, 6 trains running express in Manhattan, C trains running express to Euclid Av), found more:

- **Rerouted and express trains faded at every stop:** catching up needed a hop on the route's own patterns. It now also takes a pattern going the train's way, or, for a train on another line's track, that track between the two stations.
- **Glides starting a few units from the dot:** a rerouted train's stand point could come from two different circles. Glides now start where the dot stands (in the time-lapse too).
- **Keys swapping when one of two trains with the same trip code finished:** the other took over its dot. `TripKeys` now remembers who has each key for as long as both are seen.
- **A late train at the end of its run jumped there:** it now glides the last hop.
- **A C running express** reported standing at Broadway Junction with Euclid Av next (three stations on): an express hop like that is now a hop, and a dot standing where it's asked to stand keeps its station.
- **Stale stops at the front of a trip:** the feed kept listing a 6's passed stops minutes old, and the notebook's rule hid it as a leftover. Motion drops them (keeping the stop a train is heading for, however late), and a dot at a station the train reaches later (its last stop, or one an express passes) waits there.

Against the first run of that recording: jumps 8 → 1, going back 24 → 5, fades 81 → 46, no glides cut short; the time-lapse's jumps 15 → 3. The line runs are unchanged.

Most of the fades left were trains the feed first lists after they've already set off: the dot waiting at the first station faded across to them. A waiting dot is now tied to its station, so it glides along the line to catch up (up to 4 stations; further than that it still fades). Fades on that recording: 46 → 19, the rest being trains the feed moves more than 4 stations at once and the rerouted 5s.

A recording of the evening rush on 22 December, with a broken rail on the 1 and delays on several lines, showed one more thing: **held trains.** When a train is held, the feed freezes its predicted times instead of moving them back, so the dot left a station the train was still standing in, then had to go back. The vehicle report in the same feed, a few seconds old, says where the train is. A dot now doesn't leave a station while the report says its train is overdue and still there, and a train held for longer than about 5 minutes stays on the map instead of being dropped as a leftover (`MotionPlanner.held`, `heldLong`).

The same recording had trains rerouted onto other lines that faded where they should have glided. A 3 running local on the 1's track, its dot at 86 St, went back to 72 St when the feed made its next hop 72 St to 96 St: it now carries on along the track it's on. A 2 on the 4/5's track fell a stop behind on hops longer than the catch-up allowed (Grand Central-42 St to 14 St-Union Sq): the limit now covers an express hop or a river crossing.

After these fixes the two recordings together (33,000 glides) have 1 jump, 6 trains going back and 20 fades, and no glide cut short, off the track, or over or under the wrong line. What's left is the feed contradicting itself: a train it moves many stations at once, one it drops for minutes, one it reports back a station.

**The planner's cost.** All this made the planner slower: 8.5 ms a tick (once a second, about 760 trains). Most of it was redone every second though the data changes only every 30: each train's timeline is now kept and reused while its data and its dot's station are unchanged, the trip keys too, and the stops are checked against a set of the map's platforms. Now 2.3 ms a tick, with every result of the check unchanged; the screensaver measured 0.9–1.1% of one core (against 2.3% before, and 1.6–1.9% on 2 November).

On the first 20 minutes, the replay had no jumps, glides cut short or glides off the track; what's left is the feed's own doing (a train first seen after it has already set off, whose waiting dot fades across to it; a train the feed moves several stations at once; a train flapping in and out of the feed at New Lots Av). The time-lapse over it had no problems at all.

The station matching (§4) also separates stations that ended up on one circle group with a station they don't transfer to (for example, every Brighton line station had been matched one circle off), and applies `MAP_FIXES` for the few it still gets wrong. A fix can also place a stop that has no circle at all: Aqueduct Racetrack, shown on the paper map only as a one-way-stop arrow. `--path-report` lists the remaining straight hops and draws them over the map.

The maps are redrawn from the official PDF's own drawing instructions (`mtamap/pdfdraw.py`, `mtamap/style.py`), so they follow it closely:
- **Dotted and dashed lines** keep their pattern, like the dotted bus links to LaGuardia.
- **See-through drawing** keeps its opacity, like the Staten Island Railway's pale line.
- **Medium-weight labels** (bus labels, boroughs) are bold.
- **Station icons** (accessibility, police, warning, airport, bus) come from the map's icon font. They're drawn as shapes in their printed colors. On the dark map, icons that are only black and white (the bus, the police shield) are drawn the other way round, so they don't vanish into the black.
- **Labels keep their printed width.** They're drawn as letter outlines in Helvetica (Arial Bold for the medium weight), squeezed or stretched along their line to the width the map's own font gives them. Helvetica runs 5 to 10% wider, which made labels run into the icons beside them. The outlines make each map PDF about 2.6 MB instead of 0.45 MB, with no measurable change in drawing time.
- **Labels drawn twice** (as text and as outlined letters in the same place, like "LGA LINK Q70") keep only the outlines, since the substitute font would no longer line up.
- **Round letters drawn as outlines,** such as the G of "LGA", turn white with the rest of their label. Only truly round shapes count as station circles when drawing.
- **Express and part-time symbols** keep their look on the dark map. Express stops (the 6 and 7 express) are black diamonds with a white number, kept black like station circles. Part-time stops (the 5 on White Plains Rd) are white circles with a black number, which stays black.
- **The text position moves on past each piece of text,** as in any PDF viewer. So an icon drawn after a station name ("Dongan Hills", then the accessibility icon) lands after it, not on its first letter.
- **Land is everything white drawn before the parks,** however small or narrow. Roosevelt Island and the small islands in the harbor and Jamaica Bay are dark like the rest of the land on the dark map, and off-white on the light map.

On 31 October 2026, a comparison of the light map with the official PDF found no 60 × 60 unit area differing by more than about 2% (blurred, so font substitution barely counts). That leaves out the border, the legend and the title bar, which are dropped on purpose. The title bar's black background reaches 29 units below the top of the exported page, so everything drawn from its bottom edge up is left out (`TITLE_BAR` in `mtamap/style.py`); no map content reaches that high.

### Timing accuracy

`--timing-report` compares each dot with the real train, using the feeds themselves as the reference. The real arrival is taken from the MTA's first report that the train is standing at the station. The real departure is the last time reported before the station drops off the trip's list. The feeds are read every 15 seconds, so each reference time is good to about 15 seconds.

While a train stands at a station, some lines (the A, C and E feed, for example) keep moving its reported arrival forward to the present. The last reported arrival is therefore really the departure, and it must not be used as the arrival.

Results from 3 minutes on 2 November 2026, around midday, at the current cruise speed of 1.5 and with the motion fixes of 31 October (403 arrivals, 146 after catch-up glides, 441 departures matched to the real trains):

| Measure | Median | Middle 80% | Within 30 s | Within 60 s |
|---|---|---|---|---|
| Dot reaches a station vs the real train | 2 s late | 31 s early to 40 s late | 73% | 94% |
| Dot reaches a station after a catch-up glide | 17 s late | 4 s early to 50 s late | 62% | 95% |
| Dot leaves a station vs the real train | 42 s late | 34 s early to 96 s late | 31% | 61% |

The dot arrives when the MTA's prediction said it would: 0 s difference in the median and the middle 80%, and at most 36 s late in a few cases. Nearly all of the arrival error is the error in the MTA's own prediction at the moment the glide began. (On 28 October, at the earlier speed of 2.5 and with a different afternoon's predictions, the figures were similar: arrivals 3 s late in the median, 79% within 30 s.) Departures are late by design: the dot waits at the station and then travels about four times faster than the real train, so it leaves later and arrives on time. In the middle of a hop, the dot is usually still at the previous station or just leaving it while the real train is already on its way.


## Folder layout

```
mta-screensaver/
├── README.md                  this file
├── requirements.txt           Python packages the notebook needs
├── subway_pipeline.ipynb      the pipeline (§1–§9 + two appendices); the reference for all rules
├── live_demo.ipynb            runs the pipeline and animates trains inline for N seconds (slow, ~2 fps)
├── fast_demo.py               matplotlib demo (its window does not appear on this Mac; kept for reference)
├── mtamap/                    reads, restyles and matches the official map PDF
│   ├── pdfreader.py           minimal PDF parser (incl. RC4 decryption of the MTA file)
│   ├── pdfdraw.py             reads the PDF's drawing: paths, text and widths, the icon font, transparency
│   ├── style.py               redraws the map with matplotlib, recolored for black or in the paper colors
│   ├── match.py               matches GTFS stations to the map's route circles; draws hops along the track
│   └── __init__.py            OfficialMap: station_point, hop_line, station_extent, draw
├── data/                      downloads and notebook figures (re-creatable)
│   ├── gtfs_subway.zip        MTA static schedule
│   ├── subway_diagram.pdf     official MTA map (downloaded again when over 30 days old)
│   ├── mta_stations.csv       data.ny.gov station list (uptown/downtown labels, boroughs)
│   ├── recordings/            live feeds recorded for the motion check (tools/record_feeds.sh)
│   ├── check/                 the tests' latest results, and the reference they're compared with (tools/check.sh)
│   └── *.png                  snapshots from the notebook
├── export/                    written by §8; bundled into the Swift app at build time
│   ├── map_black.pdf          the recolored map (black land, dark water and parks); 1 PDF point = 1 map unit (1656 × 1978)
│   ├── map_light.pdf          the same map in the paper map's colors, for light mode
│   ├── network.json           stations, platforms, routes, stopping patterns, hop times, focus views
│   └── schedule.json          the whole timetable, compactly: what lines without live data run on
├── swift/                     the macOS app and screensaver (see swift/README.md)
│   ├── Shared/                code shared by the screensaver, the preview app and the sandbox
│   ├── PreviewApp/            the SubwayPreview development app
│   ├── Sandbox/               the SubwaySandbox app: send trains by hand (no live data)
│   ├── Tests/                 the SubwayTests app: runs the tests in tools/ and shows how they went
│   ├── Saver/                 the SubwaySaver screensaver entry point
│   ├── SubwaySaver.xcodeproj  generated by tools/gen_xcodeproj.py
│   └── build/                 build output (safe to delete)
├── tools/
│   ├── gen_xcodeproj.py       regenerates the Xcode project file
│   ├── make_icons.swift       draws the app icons
│   ├── setup.sh               one command from a fresh copy to an installed screensaver (Python, notebook, build)
│   ├── install_apps.sh        builds the preview app, the sandbox and the tests app and installs them in ~/Applications
│   ├── check.sh               the full check: the map's drawing, every line, and every recording replayed, against the saved results
│   ├── record_feeds.sh        records the live feeds into data/recordings/ for the check
│   ├── install_saver.sh       builds the screensaver and installs it in ~/Library/Screen Savers
│   ├── compare_swift_python.py  checks Swift places every train exactly where the notebook does
│   ├── test_saver.swift       loads the built screensaver as macOS does, runs it, measures CPU and memory
│   └── gtfs-realtime.desc     feed schema, for regenerating the Swift feed decoder
└── archive/                   earlier versions of the notebook
```


## Data sources

| Source | Used for | Key |
|---|---|---|
| [MTA GTFS static schedule](https://rrgtfsfeeds.s3.amazonaws.com/gtfs_subway.zip) | Stations, stopping patterns, scheduled hop times, track shapes | None |
| [MTA GTFS-Realtime feeds](https://api.mta.info/) (`api-endpoint.mta.info/Dataservice/mtagtfsfeeds/nyct%2Fgtfs…`, 8 feeds) | Live trips and predicted arrivals | None |
| [MTA subway service alerts](https://api.mta.info/) (`…/camsys%2Fsubway-alerts`, GTFS-Realtime) | Delays, suspensions, reroutes, skipped stops and station notices for the next-train board | None |
| [National Weather Service station reports](https://www.weather.gov/documentation/services-web-api) (`api.weather.gov/stations/KLGA/observations/latest`) | Rain and snow over the map | None |
| [Official MTA subway map](https://www.mta.info/map/5256) (vector PDF) | The map itself, and where each station sits on it | None |
| [data.ny.gov MTA Subway Stations](https://data.ny.gov/Transportation/MTA-Subway-Stations/39hk-dx4f) | "Uptown" / "Downtown" labels per station, borough | None |

One round of the 8 live feeds is about 140 KB compressed. At one round every 30 seconds, that is about 17 MB per hour while the screensaver runs. The alerts feed is about 400 KB (mostly planned work for later dates) and is downloaded every 5 minutes, about 5 MB per hour more (none with alerts turned off). Requests identify the app with a `User-Agent` naming the project.


## Running it

### Installing on another Mac

Anyone can build this for their own personal use on their own Mac. The repository holds only the code: the map and the train data are not in it, so each person makes their own copy from the MTA's public files (which also keeps to the map's personal-use terms; see "Permissions and sharing").

What it needs:

- macOS 14 (Sonoma) or later, Apple Silicon or Intel.
- Xcode 16 or later, from the Mac App Store (the Command Line Tools alone are not enough). Open it once after installing. No Apple developer account: the build is signed for that Mac only.
- An internet connection, to set up and to run.

Nothing else: Xcode brings Git and Python 3, and the setup installs the Python packages it needs.

Get the code from GitHub, either with Git (it comes with Xcode; open Xcode once first):

```bash
git clone https://github.com/milopowell/mta-subway-screensaver.git
```

or with the green **Code** button > **Download ZIP** on the GitHub page, then unzip it. Either way you get a folder named `mta-subway-screensaver` (`mta-subway-screensaver-main` for the ZIP). With Git, later updates are `git pull` and running the setup again; with a ZIP, download it again.

Then one command, from inside that folder, does the rest (about 10 minutes the first time):

```bash
zsh tools/setup.sh
```

It checks the Mac, sets up a private Python environment in `.venv` with its own Jupyter kernel (nothing else on the Mac changes, and any other Python or Jupyter setup can't get in the way), runs the notebook to download the MTA's schedule, map and station list and draw the maps, and builds and installs the screensaver. Then it opens System Settings > Screen Saver: choose **Subway**, and **Options…** sets your stations, the magnification and the appearance. Add `--apps` to install the preview app, the sandbox and the tests app too. If a step fails, it stops and says what went wrong and what to do (for example, that Xcode needs opening once, or that a download failed). Run it again at any time; steps already done go quickly.

Run it again after the MTA publishes a new schedule: the export's expires (currently on 15 May 2027), and from two weeks before, the screensaver shows a note saying so. The app keeps working after it, but new stopping patterns are unknown to it.

If the screensaver or the preview app ever starts without its map or data (a build made before the notebook ran, or a damaged export), it shows what's wrong and this command instead of a black screen.

**By hand**, the same steps are: `pip install -r requirements.txt` (Anaconda's base environment has most of the packages), run the notebook (`jupyter nbconvert --to notebook --execute --inplace subway_pipeline.ipynb`), then `zsh tools/install_saver.sh`, and `zsh tools/install_apps.sh` for the apps. Homebrew and the protobuf tools are only needed to regenerate the feed decoder.

### The notebook

Open `subway_pipeline.ipynb` in Anaconda Navigator's Jupyter Notebook (the **base** environment, which has every package the notebook needs) and run it top to bottom. Every setting is in the single settings cell in §1. The first run downloads the schedule and the map; later runs reuse them.

To run it non-interactively:

```bash
~/anaconda3/bin/jupyter nbconvert --to notebook --execute --inplace ~/mta-screensaver/subway_pipeline.ipynb
```

### Installing the apps

```bash
zsh ~/mta-screensaver/tools/install_apps.sh
```

This builds the preview app, the sandbox and the tests app and installs them in `~/Applications` (your own Applications folder, no password needed), replacing earlier copies. From there Spotlight, Launchpad and the Dock find them like any other app: search "Subway Preview", "Subway Sandbox" or "Subway Tests", and to keep one in the Dock, right-click its icon and choose Options > Keep in Dock.

The installed copies don't change by themselves: committing, pulling or rebuilding leaves them as they were until the script runs again. So run it after any change you want to use, and after refreshing the schedule (the maps and network data are copied into each app when it's built). Your settings carry over, since macOS keeps them by the app's identity rather than its location, and a Dock icon keeps working because the new copy goes in the same place.

Two things keep it clear which version you're running:

- **A version stamp.** Each installed copy records the commit it was built from and the date; its About window (in the app menu) shows it, e.g. "Commit ba4aa83, 29 Oct 2026", with "plus uncommitted changes" when the code differed from that commit. A copy started from Xcode or the build folder says "Development build". To go back to an earlier version, check out that commit and run the script.
- **One copy that counts.** Every build also leaves a copy in `swift/build/`. The script hides that folder from Spotlight and registers the installed copies with macOS as the ones to open, so searching "Subway" finds only them.

The screensaver has its own script, `tools/install_saver.sh` (see "The screensaver" below).

### The preview app

To build it without installing (for development), use the scheme (a target build skips the SwiftProtobuf package), then open it:

```bash
cd ~/mta-screensaver/swift && xcodebuild -project SubwaySaver.xcodeproj -scheme SubwayPreview -configuration Release -destination 'platform=macOS' -derivedDataPath build/DerivedData -clonedSourcePackagesDirPath build/SourcePackages build
```

```bash
open ~/mta-screensaver/swift/build/DerivedData/Build/Products/Release/SubwayPreview.app
```

Or open `swift/SubwaySaver.xcodeproj` in Xcode, choose the SubwayPreview scheme and press Command-R.

The app has two layouts, chosen from the View menu and remembered between runs:

- **Split View** (Command-1): the whole map on the left. On the right, a magnified map of the home stations sits above the next-train board, which is only as tall as its content: three trains each way for one station, two for more.
- **Close-up** (Command-2): one section of the map fills the window at a readable zoom, centered on the home stations. The next-train board is a card in the bottom-left corner.

The magnified map's **magnification** is "Fit stations" (framed on your stations) or a fixed 2×, 3×, 4×, 6× or 8×: multiples of the whole map fitted to the screen, so they mean the same on any display. Choose it at the bottom of the tram-button panel; Command-plus and Command-minus step through the choices.

The tram button in the bottom-right corner opens the home-station picker. Your chosen stations (up to four, which is what the board has room for) are listed at the top, in the order the next-train board shows them, with buttons to reorder or remove them; a dot under a line's symbol marks lines serving one of them. Below are a search box, a row of route symbols for browsing one line's stations in order from its northern end, and every station grouped by borough with its route symbols and an Add / Added button. Control-Command-F toggles full screen.

### The sandbox

SubwaySandbox is a separate app for sending trains by hand and trying out new features. It uses no live data and shares no settings with the preview app or the screensaver, only the drawing and motion code, so it moves a train you send exactly as the screensaver would move a real one. Choose a route, two of its stations and a pace, then Send. You can make a train run late or jump ahead to watch how the motion corrects. **Line runs** play the line runs above on the map: one train at a time along a line's busiest pattern each way (or every pattern), or every line's in turn, with the problems listed and ringed in red; **Speed** runs the sandbox's clock up to 60 times faster, so a whole line takes a minute or two. Build it with the scheme `SubwaySandbox`; details are in [swift/README.md](swift/README.md#sandbox).

### iPhone and iPad

Most of the code would carry over: the network data, placing trains, the motion planner and the feed client are plain Swift with no Mac-only parts. What changes:

- **Drawing.** The map panel and the dots use Core Animation, which iOS has too; only the AppKit views (the board, the picker, the Options sheet) would be rewritten in UIKit or SwiftUI. The map PDF draws the same way.
- **Where it runs.** iOS has no screensavers. The closest equivalents are an app you leave open on a stand (with the screen kept awake), home-screen and lock-screen widgets (built with WidgetKit), and a Live Activity on the lock screen counting down to your next train.
- **What it needs.** An Apple developer account (99 dollars a year) to install on a phone for more than a week at a time, and an iOS target in the project.

### The screensaver

```bash
zsh ~/mta-screensaver/tools/install_saver.sh
```

This builds `SubwaySaver.saver` and copies it to `~/Library/Screen Savers`, then restarts macOS's screensaver host so the new version loads. Choose **Subway** in System Settings > Screen Saver. The screensaver always shows the close-up: the magnified map filling the screen, centered on your stations. Its **Options…** sheet sets those stations (up to four), the magnification, the appearance, the train board and the service alerts; the screensaver keeps its own settings, separate from the preview app's. Run the script again after any change (including a re-run of the notebook's export).

**Burn-in protection.** A screensaver may show for hours, and OLED displays can keep a faint ghost of a picture left unchanged for a long time. So every 4 minutes the whole screensaver view glides, over 20 seconds, to the next of 8 positions on a circle 6 points across: the map, the trains, the board and the notes together. It's far too slow to notice, and the map is drawn 6 points larger than the screen on every side, so no gap opens at an edge. It costs almost nothing: a few points of movement at about 10 frames a second, once every 4 minutes. The preview app doesn't drift (`--drift STEP` renders a snapshot at a drift position, for testing).

The screensaver shares one feed download among all its views (one per display, plus the thumbnail in System Settings), and stops all downloads and timers when macOS announces the screensaver is ending (`com.apple.screensaver.willstop`), since recent macOS does not always call `stopAnimation()`. While the display sleeps it pauses downloads and updates, and resumes when it wakes.

### The tests app

**Subway Tests** runs all of the project's tests from one window and says in plain words how each one went. Press **Run All Tests** (Command-R): it builds the code as it is now, then runs everything, which takes about 3 minutes and doesn't cover the screen. The list on the left has a green check, an orange triangle (worth a look) or a red mark for each test; choosing one shows what it checks, its numbers beside the saved ones, any pictures it made (what the screensaver showed, its Options sheet) and its full report. Any test can also be run by itself.

| Section | What's tested |
|---|---|
| Setup | The map, station data and timetable are there, and the timetable is current; the code builds |
| The Screensaver | The built `.saver`, loaded as macOS does: it starts, stays light on the processor, stops completely and opens its Options sheet; starting without internet; the sandbox's pretend trains |
| The Map, Every Line, Recorded Trains | The full check (see The motion check): each count is compared with the reference, and more problems than before is a failure |
| Live Trains | A minute of live trains, each move checked; the notebook and the app place the same trains in the same spots |
| Longer Tests | Run by their own buttons: arrival times against the real trains (5 minutes), and memory over half an hour |

The app only starts the tests and reads their results: each is defined in `tools/check.sh`, and `zsh tools/check.sh --only NAME` runs the same one from Terminal. It needs the project's folder and Xcode, so it's a tool for working on the screensaver rather than for using it. It remembers the last results (`data/check/tests.json`) and which commit they were for. Keep the lid open during a run: a test the Mac sleeps through is marked as not counting. Saving results as the new reference is still done from Terminal, with `zsh tools/check.sh --update`.

### Tests and measurements

The tests app covers the ones that matter most; these are all of them, for a closer look. All of these run the preview app's executable from Terminal. The commands in this README assume the project is at `~/mta-screensaver`; a copy downloaded from GitHub is in a folder named `mta-subway-screensaver`, so adjust the path.

```bash
cd ~/mta-screensaver/swift && APP=build/DerivedData/Build/Products/Release/SubwayPreview.app/Contents/MacOS/SubwayPreview
```

| Command | What it does |
|---|---|
| `$APP --snapshot out.png --live` | Renders the full view with live trains to a PNG, without a window |
| `$APP --snapshot out.png --live --layout closeUp --home 122,A21` | The same, in a given layout and with given home stations (the saved choices are unchanged) |
| `$APP --snapshot out.png --live --weather snow` | The same with rain or snow, whatever the weather: `light-rain`, `rain`, `heavy-rain`, `light-snow`, `snow`, `heavy-snow`, `sleet` or `dry` (also works without `--snapshot`, for the window) |
| `$APP --time-lapse-report --record 420 --seconds 60` | Records live history for 7 minutes, replays it, and checks every glide starts where its dot is |
| `$APP --path-audit --seconds 180` | Runs live motion and reports glides off the drawn track, position jumps, fades, short sideways moves (with what the feed said about each train and why the planner moved it), rerouted hops and the slowest glides |
| `$APP --path-report out` | Checks the track every hop follows; writes `out.png` with straight hops in red |
| `$APP --replay ../data/recordings/NAME [--time-lapse] [--follow TRIP]` | Replays a recording through the motion (or the time-lapse) and checks every train's moves (see The motion check) |
| `$APP --line-runs --png out` | Runs one train along every stop pattern of every line and checks every move its dot makes (see Line runs); `out/` gets a map per route and a close-up of each problem |
| `$APP --drawing-audit ../data/subway_diagram.pdf [--light]` | Compares our drawing of the map with the MTA's PDF, pixel by pixel: every line in place, whole and in its color, and no stray marks |
| `$APP --pixel-audit [--light]` | Follows every hop over the finished map picture: is the dot hidden exactly where another line is drawn over its track? |
| `$APP --film-audit` | Has Core Animation draw the real dots along every crossing and reads the pictures back |
| `$APP --station-audit --png out [--light]` | Where a train of every route stands at every stop; `out/` gets a sheet per route |
| `$APP --picker-snapshot out.png --line A` | Renders the home-station picker (optionally browsing one line) |
| `swiftc -O tools/test_saver.swift -o /tmp/test_saver && /tmp/test_saver swift/build/DerivedData/Build/Products/Release/SubwaySaver.saver /tmp/saver` | Loads the built screensaver as macOS does, runs it on live data, renders it, measures CPU, and checks it stops on `willstop` |
| `$APP --timing-report --seconds 180` | Compares each dot's arrival at, and departure from, a station with when the real train got there |
| `$APP --dump-placements out.json --feeds-dir DIR --now UNIXTIME` | Places every trip from saved feeds and writes the positions |
| `$APP --plan-report --seconds 95` | Runs the motion planner on live data and reports glide speeds, trains in motion, catch-ups and jumps |
| `$APP --plan-report --simulate-outage gtfs-ace` | The same, with that feed (or `all`) failing after the first download |
| `open SubwayPreview.app --args --simulate-outage all` | Opens the preview window with every feed failing after the first download: their trains keep their last predictions for 5 minutes, then run from the timetable |
| `open SubwayPreview.app --args --offline` | Opens the preview window as if started without internet: every line runs from the timetable |
| `$APP --snapshot out.png --offline` | Renders the view with the timetable's trains for now, as when starting without internet |
| `$APP --snapshot out.png --live --simulate-outage gtfs-ace --outage-age 400` | Renders a partial outage: that feed failed 400 s ago (past the 5-minute hold), so the A, C, E and Rockaway shuttle run from the timetable while the rest is live |
| `$APP --handoff-report` | Starts the motion planner on the timetable, switches it to live data, and reports how many scheduled trains carried on as their live twin, faded across, or faded out |
| `~/anaconda3/bin/python ~/mta-screensaver/tools/compare_swift_python.py FEEDS_DIR $APP` | Downloads the feeds once, places trains in both Python and Swift, and compares them train by train |

The status line in the preview app shows the train counts and the app's own CPU use.


## Settings worth knowing

| Setting | Where | Default | Effect |
|---|---|---|---|
| `STALE_AFTER_S` | notebook §1 (exported) | 300 | Trips with older data are dropped |
| `PARK_WINDOW_S` | notebook §1 (exported) | 600 | Trains leaving a terminal within this many seconds are shown parked; later ones are hidden |
| `TRAIN_DOT_UNITS` | notebook §1 (exported) | 6.5 | Train dot size in map units, before on-screen limits |
| `FOCUS_VIEWS` | notebook §1 (exported) | 5 presets | Named groups of stations for magnified views |
| `STATIC_MAX_AGE_DAYS` | notebook §1 | 7 | The schedule and the station list are downloaded again when older than this. The station list has two addresses (`STATIONS_URLS`), tried in turn: data.ny.gov retired the one used before in December 2026. It only supplies labels, so if both fail the export goes on with the copy it has, or with plain Northbound / Southbound |
| `MAP_MAX_AGE_DAYS` | notebook §1 | 30 | The official map is downloaded again when older than this; a new edition goes through the station matching like any other |
| `cruiseSpeed` | `swift/Shared/MotionPlanner.swift` | 1.5 | Glide speed in map units per second. Higher means brisker motion and longer station waits; lower keeps dots closer to the real trains mid-hop |
| `WATER`, `PARKS` | `mtamap/style.py` | dark navy, dark green | Tints for water and parks on the black map (re-run §8 and rebuild after changing) |
| `HATCH`, `HATCH_WIDTH`, `HATCH_WASH` | `mtamap/style.py` | 30 stripes per inch, 0.8, 35% | Part-time services (the Z, the 7 express, …) are hatched lines on the paper map: the PDF paints them with a pattern of diagonal stripes in the route's color. They're drawn the same way, with a faint wash of the color under the stripes on the dark map (re-run §8 and rebuild after changing) |
| `catchUpSpeed` | `swift/Shared/MotionPlanner.swift` | 3.5 | Fastest glide when a train is behind the data |
| `correctionSpread` | `swift/Shared/MotionPlanner.swift` | 12 | Corrections wait up to this many seconds (fixed per train), so they don't all happen right after a download |
| `settleSeconds` | `swift/Shared/MotionPlanner.swift` | 40 | A standing train moves elsewhere only once the data has put it there this long, so it doesn't shuttle between two stations |
| `minTravelSeconds` | `swift/Shared/MotionPlanner.swift` | 4 | Shortest glide, so very short hops do not flick past |
| `maxTravelSeconds` | `swift/Shared/MotionPlanner.swift` | 40 | Longest glide: hops drawn long on the map (96 St to 110 St on the 2 and 3) glide faster instead of crawling |
| `pollInterval` | `swift/Shared/FeedClient.swift` (FeedHub) | 30 | Seconds between feed downloads |
| `retryInterval` | `swift/Shared/FeedClient.swift` (FeedHub) | 10 | Seconds before retrying after a round in which any feed failed; doubled after each further failed round |
| `maxRetryInterval` | `swift/Shared/FeedClient.swift` (FeedHub) | 120 | Longest wait between retries when every feed fails (when only some fail, the wait stops at `pollInterval`) |
| home stations | tram-button panel, or the screensaver's Options sheet | Times Sq-42 St (1, 2, 3) | Up to 4 stations, shown in the magnified view and on the next-train board. The default is central and familiar, so a new screensaver opens on Midtown |
| magnification | tram-button panel, Options sheet, Command-plus / minus | Fit stations | Fit stations, or 2× to 8× the whole map fitted to the screen |
| layout | View menu (saved) | Split View | Split View or Close-up |
| `MAP_FIXES` | notebook §1 | 8 stations | Stations the automatic map matching places on the wrong circles: station ID → a point on its correct circles (§4); a point with no circle within 6 units places the stop right there |
| appearance | Appearance menu, or the Options sheet | Dark | Dark, Light, Match the Mac (follows System Settings > Appearance), or Light by day (7 AM to 7 PM; `dayStartHour` and `dayEndHour` in `swift/Shared/SubwaySettings.swift`) |
| train board | Appearance > Train Board, or the Options sheet | Glass | In the close-up, the next-train board sits on Liquid Glass (macOS 26; a frosted blur before), on clear glass (the map shows through unblurred; drawn by the board itself, since Apple's clear glass style looked like regular glass in the screensaver), or on a solid card. In the split layout it is always solid |
| text backdrops | Appearance > Train Board, or the Options sheet | on | On clear glass, a rounded patch behind the heading, the clock, each station name, the direction labels and each train, so the rest of the board can stay clear |
| service alerts | View > Show Service Alerts, or the Options sheet | on | The board lists the MTA's alerts for each home station's lines (see Service alerts above); off, it leaves them out and the alerts feed isn't downloaded |
| rain and snow | View > Show Rain and Snow, or the Options sheet | on | Rain or snow falls over the map while it's raining or snowing in New York (see Rain and snow above); off, the weather isn't downloaded |
| glass tint | Appearance > Train Board, or the Options sheet (slider) | 30% | How strongly the glass is tinted with the theme's background: lower is more see-through, higher is easier to read over a busy map |
| `LAND_LIGHT` | `mtamap/style.py` | off-white | Land color of the light map (re-run §8 and rebuild after changing) |
| time-lapse | Debug menu or `--time-lapse` (testing) | off | Replay of the last 30 minutes at 20 times speed. `speed`, `window` and `minimumHistory` are in `swift/Shared/TimeLapse.swift` |

Settings marked "exported" take effect in the app only after re-running §8 and rebuilding.


## Refreshing the schedule and the map

The MTA republishes the static schedule several times a year, and updates the official map now and then: the edition of 3 November 2026 renamed Jamaica Center-Parsons/Archer to Jamaica Center-York College and dropped a warning icon at Coney Island. The current export was built on 3 November 2026 from that map and the fall 2026 schedule, valid **1 November 2026 to 15 May 2027**. `zsh tools/setup.sh` does all of the following; by hand:

1. Run the notebook. When the schedule zip and the station list are older than `STATIC_MAX_AGE_DAYS` (7 days), §1 downloads them again; when the map is older than `MAP_MAX_AGE_DAYS` (30 days), §4 downloads it again and says whether it's a new edition. If a download fails, the copy already there is used.
2. Check the §4 matching report. Every station should still be matched to the map; a new or renamed station would show up here.
3. Run §8. It re-exports the maps, `network.json` and `schedule.json`, and asserts the export still places trains exactly like §6.
4. Reinstall (`tools/install_saver.sh`, and `tools/install_apps.sh` for the apps) so they bundle the new files.


## Known limitations and risks

These are the issues most likely to affect how smoothly the app runs, roughly in order of urgency.

1. **The schedule expires on 15 May 2027.** From two weeks before, a corner note says so ("Timetable ends …"), and after it "Timetable out of date since …", both asking to run the setup again: the screensaver can't refresh its own data. The live feeds keep working afterwards, and offline the app runs the timetable for the same day of the week. But any new stopping pattern in the next schedule is unknown to the app: a train on one may skip the motion planner's timeline and fade between stations, and offline service follows the old timetable. Refresh as described in "Refreshing the schedule and the map" once the MTA publishes the new file.
2. **macOS screensaver hosting.** Third-party screensavers run inside Apple's `legacyScreenSaver` process, which stays loaded after the screensaver closes, so the saver stops all its work on `com.apple.screensaver.willstop`. It has been tested on screen, on 2 November 2026:
   - The screensaver started, and the Mac locked with it.
   - The display slept and woke, and the Mac was unlocked, then locked and unlocked again.
   - Throughout, after the screensaver ended, Apple's process stayed loaded at 0.0% CPU for 5 minutes.

   macOS can leave the screensaver running while the display sleeps, until the Mac is woken. So downloads and updates pause when the display sleeps and resume when it wakes (Apple's process at 0.0% CPU with the display dark, against 0.1–19% before this). Not yet tested: several displays.
3. **Network and battery while the screensaver runs.** About 22 MB per hour (17 for the trains, 5 for the alerts) and 1–2% of one core while it shows, and nothing while the display sleeps. On battery, the app could also poll less often.

   Memory, measured on 13 November 2026 (`test_saver --soak 3600`, one hour on live data): the screensaver stayed at 53–62 MB (56 on average) with no upward trend, at 1.0–1.6% of one core (1.3% on average), and stopped cleanly afterwards (0.01%). That's a little more memory than on 2 November (47–55 MB), since each train's timeline is kept between downloads, and less CPU (1.6–1.9% then). On 23 December, with the weather and the moving alerts added, another hour gave 52–62 MB (56 on average) at 1.5% of one core on average. The memory it actually had in use stayed at 28 MB from the 30th minute to the 58th, and macOS's `leaks` tool found none; the rest is memory it has given back that macOS hasn't collected yet, which comes and goes. So the memory test judges growth by the memory in use, and says so if that rises by more than 5 MB an hour. Apple's screensaver host running it held about 155 MB on 2 November. The preview app held at 61–63 MB in its default window and settled at about 100 MB in a larger one (bigger map images), as measured on 29 October.
   Drawing the screen costs more than the screensaver's own work, and it counts as macOS's (the WindowServer process), not the screensaver's. Whenever anything moves, macOS puts the whole screen together again, on a 120 Hz display up to 120 times a second. `TrainLayers` keeps this down in two ways: movements and fades run at 30 frames a second (60 for the few fast glides), and trains outside the close-up, most of the city, aren't animated at all. Neither helps much alone, because a single fade at the full rate keeps the whole screen redrawing. Measured on 22 December 2026, full screen on a 14" MacBook Pro (M2 Pro), before and after this change:

   | | WindowServer, % of one core | Chip power (processor, graphics, memory) |
   |---|---|---|
   | Close-up | 44% → 15% | 2.2 W → 1.2 W |
   | Close-up in the rain | 44% → 16% | 3.6 W → 2.1 W |
   | Split view | 44% → 15% | 2.6 W → 1.2 W |
   | Close-up while alert lines slide | 45% → 25% | 2.7 W → 2.1 W |

   With no trains at all it is 2% and 0.4 W. A sliding alert line runs at 60 frames a second, since text sliding at 30 is harder to read. So it slides once and then rests for 30 seconds, and while it rests the close-up costs what it does without alerts (15%). The power figures come from the chip's own energy counters; the display's backlight isn't included.
4. **Two copies of the placement rules.** `locate` exists in Python and in Swift. A change to one must be made in the other and checked with `tools/compare_swift_python.py`. The smooth-motion planner, the timetable trains and the route bullets exist only in Swift, by design: the notebook places trains and checks the data, and the app animates them.


## Version control

The project is a public GitHub repository (github.com/milopowell/mta-subway-screensaver). It holds code only: the MTA's files (schedule, map, station list), the notebook's export and every image of the map are left out (see `.gitignore`), and notebooks are committed without their outputs. After cloning:

1. Set up the notebook filter once (it strips outputs when committing; your local notebooks keep theirs):
   ```bash
   git config filter.strip-notebook-outputs.clean "$HOME/anaconda3/bin/jupyter nbconvert --ClearOutputPreprocessor.enabled=True --to=notebook --stdin --stdout --log-level=ERROR" && git config filter.strip-notebook-outputs.smudge cat
   ```
2. Run `zsh tools/setup.sh` (or the notebook and install scripts by hand, as above): it downloads the MTA files into `data/`, writes `export/`, and installs the screensaver.

The screensaver's thumbnail is local only, since it shows MTA artwork.

## Permissions and sharing

The map is MTA artwork. Its own notice says it may not be reproduced without the MTA's written permission, so the app and screensaver built from it are for personal use only. Share the code, not a built app or screensaver: each person builds their own (see "Installing on another Mac"). Appendix A of the notebook draws a generated diagram from the schedule alone. That diagram is the shareable fallback if this project is ever distributed.

The schedule and the live feeds are public MTA data and need no key.
