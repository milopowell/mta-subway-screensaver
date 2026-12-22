"""The official MTA subway diagram, recolored for a black background, with GTFS stations located on it.

Personal use only: the diagram states it "may not be reproduced without written permission from the
Metropolitan Transportation Authority". Don't redistribute the map or anything rendered from it.
"""
from collections import Counter, defaultdict

import numpy as np
from shapely.geometry import LineString, Point

from . import match as M
from . import style as S
from .pdfdraw import interpret

PAGE_W, PAGE_H = 1656.0, 2016.0
MAP_H = S.TITLE_Y  # the map without the title bar


class OfficialMap:
    def __init__(self, pdf_path, stops, stations, patterns, COLOR, complex_of=None, fixes=None, verbose=True):
        """`complex_of` (station → complex ID, from §2) tells stations that share a transfer complex, which may
        share a circle group, from stations matched to the same group by mistake (those get separated).
        `fixes` (station → (x, y) map point) overrides the matching: the station takes the circle group nearest
        that point. For the few stations the automatic matching still gets wrong."""
        self.COLOR = COLOR
        it = interpret(str(pdf_path))
        self.drawing = {"paths": it.paths, "texts": it.texts, "icons": it.icons}  # icons: for drawing only
        self.bullets = S.prepare(self.drawing)

        parent_of = {s: (p if isinstance(p, str) else s) for s, p in zip(stops["stop_id"], stops["parent_station"])}
        served, served_trips = defaultdict(set), defaultdict(Counter)
        for p in patterns.itertuples():
            for s in p.stops:
                served[parent_of[s]].add(p.route_id)
                served_trips[parent_of[s]][p.route_id] += p.n_trips
        st = stations[stations["stop_id"].isin(served)]
        ids = list(st["stop_id"])
        xy = np.column_stack([st["x"], st["y"]])
        names = dict(zip(st["stop_id"], st["stop_name"]))
        groups = {s: {COLOR[r] for r in served[s]} for s in ids}
        seqs = [(p.route_id, [parent_of[s] for s in p.stops]) for p in patterns.itertuples()]

        # 1. route lines and station circles
        self.lines, _ = M.route_color_lines(self.drawing, COLOR)
        # The track trains follow: the route lines plus the hatched part-time track (the 5 in the Bronx), which the
        # station matching leaves out.
        self.track_lines, _ = M.route_color_lines(self.drawing, COLOR, patterns=True)
        # The same lines one stroke at a time in drawing order, for which of two crossing lines is on top.
        self.strokes = [(order, color, [LineString(line) for line in lines])
                        for order, color, _, lines in M.route_strokes(self.drawing, COLOR, patterns=True)[0]]
        self.circles = M.station_circles(self.drawing, self.lines)
        labels = M.labels_index(self.drawing)
        # 2. first match using line colors only
        clusters = M.cluster_circles(self.circles)
        assigned, _ = M.match_stations(clusters, ids, xy, names, groups, labels)
        n1 = len(assigned)
        # 3. learn which glyph is which route, re-cluster with route identities, match again
        self.glyph_route, _ = M.learn_glyphs(self.circles, clusters, assigned, served_trips, COLOR)
        self.clusters = M.cluster_circles(self.circles, glyph_route=self.glyph_route, COLOR=COLOR)
        assigned, _ = M.match_stations(self.clusters, ids, xy, names, groups, labels, station_routes=served, COLOR=COLOR)
        n2 = len(assigned)
        # 4. fill gaps along routes, tidy up the order, fill again
        added = M.complete_chains(assigned, self.clusters, seqs, served)
        moves = M.refine(assigned, self.clusters, seqs, served, names, labels, COLOR)
        added2 = M.complete_chains(assigned, self.clusters, seqs, served)
        # 5. separate stations that ended up sharing a circle group with a station they don't transfer to
        separated = M.separate_shared(assigned, self.clusters, seqs, served, complex_of or {}) if complex_of else 0
        # 6. manual fixes
        centers = np.array([c["center"] for c in self.clusters])
        circle_xy = np.array([c["center"] for c in self.circles])
        for station, point in (fixes or {}).items():
            distance = np.linalg.norm(centers - np.asarray(point), axis=1)
            if np.linalg.norm(circle_xy - np.asarray(point), axis=1).min() > 6:
                # A stop drawn without circles (Aqueduct Racetrack's one-way-stop arrow): a group of its own there.
                self.clusters.append({"members": [], "center": np.asarray(point, float), "groups": [], "routes": set()})
                assigned[station] = len(self.clusters) - 1
            else:
                assigned[station] = int(distance.argmin())

        self.assigned, self.names, self.served = assigned, names, served
        # Which routes run between each pair of neighboring stations, busiest first (for rerouted trains).
        trips_between = defaultdict(Counter)
        for p in patterns.itertuples():
            seq = [parent_of[s] for s in p.stops]
            for x, y in zip(seq, seq[1:]):
                if x != y:
                    trips_between[(x, y)][p.route_id] += p.n_trips
        self.routes_between = {pair: [r for r, _ in c.most_common()] for pair, c in trips_between.items()}
        # Each route's station sequences, busiest first (for a train skipping stops on another line, see pair_line).
        self.sequences = [(p.route_id, [parent_of[s] for s in p.stops])
                          for p in sorted(patterns.itertuples(), key=lambda p: -p.n_trips)]
        # Each route's stop before and after each station, busiest first (for routes with no circle there).
        neighbors = defaultdict(Counter)
        for p in patterns.itertuples():
            seq = [s for k, s in enumerate(parent_of[x] for x in p.stops) if k == 0 or parent_of[p.stops[k - 1]] != s]
            for x, here, y in zip(seq, seq[1:], seq[2:]):
                neighbors[(p.route_id, here)][(x, y)] += p.n_trips
        self.neighbors = {key: [pair for pair, _ in c.most_common()] for key, c in neighbors.items()}
        self._hop_cache = {}
        self._through = {}
        self.symbols = self.find_symbols()  # the map's other markers: diamonds, white part-time circles, the Z's circles
        self.report = {
            "paths": len(it.paths), "labels": len(it.texts), "station circles": len(self.circles),
            "circle groups": len(self.clusters), "glyphs learned": len(self.glyph_route),
            "matched (colors only)": n1, "matched (with glyphs)": n2,
            "filled along routes": len(added) + len(added2), "order fixes": moves, "separated": separated,
            "manual fixes": len(fixes or {}), "part-time symbols": len(self.symbols),
            "matched (final)": len(assigned), "GTFS stations": len(ids),
        }
        if verbose:
            for k, v in self.report.items():
                print(f"{k:>24}: {v}")

    # ---- positions ----
    def circle_routes(self, i):
        return set(self.glyph_route.get(self.circles[i]["glyph"], ()))

    def find_symbols(self):
        """(route, station) → the center of the route's own marker there, for the markers that aren't dark circles with a
        letter the matching knows. The map marks part-time service apart, on its own hatched track or beside the line:

        * **black diamonds** with a number: the 6 and 7 expresses (6X, 7X), beside the local's circle;
        * **the Z's circles**, on the hatched track along the J (the matching takes their letter for a variant of the J);
        * **white circles** with a black letter: stops a route makes only part of the day (the 5 along the 2 in the
          Bronx, the D north of 155 St, the 4 at 138 St, the J's rush-hour skips)."""
        paths = self.drawing["paths"]
        middle = lambda p: (np.asarray(p["lo"], float) + np.asarray(p["hi"], float)) / 2
        near = lambda q, r: float(np.linalg.norm(np.asarray(q, float) - np.asarray(r, float)))
        solid = {i for i, *_ in M.route_strokes(self.drawing, self.COLOR)[0]}
        hatched = [(color, LineString(line)) for i, color, _, lines in M.route_strokes(self.drawing, self.COLOR, patterns=True)[0]
                   if i not in solid for line in lines]

        # The Z: the letter (glyph) drawn on the hatched track in its color, taken for the J's.
        if "Z" in self.COLOR and not any("Z" in routes for routes in self.glyph_route.values()):
            on_hatched = Counter(c["glyph"] for i, c in enumerate(self.circles) if "J" in self.circle_routes(i)
                                 and any(color == self.COLOR["Z"] and line.distance(Point(c["center"])) < 1.5 for color, line in hatched))
            for glyph, _ in on_hatched.most_common(1):
                self.glyph_route[glyph] = ("Z",)

        found = {}
        # Diamonds: each beside its base route's circle, at the station that circle belongs to.
        for p in paths:
            if not p.get("diamond") or S.cropped(p["lo"], p["hi"]):
                continue
            d = middle(p)
            for station, k in self.assigned.items():
                for i in self.clusters[k]["members"]:
                    for base in self.circle_routes(i):
                        if base + "X" in self.COLOR and near(self.circles[i]["center"], d) < 12 \
                                and base + "X" in self.served.get(station, ()):
                            found[(base + "X", station)] = tuple(d)
        # White circles: on the track of a route that stops there and has no other marker.
        white = [middle(p) for p in paths if p["fill"] is not None and S.is_neutral(p["fill"]) and S.lum(p["fill"][:3]) > 0.93
                 and p["curves"] and not S.cropped(p["lo"], p["hi"])
                 and 6 < p["hi"][0] - p["lo"][0] < 10 and abs((p["hi"][0] - p["lo"][0]) - (p["hi"][1] - p["lo"][1])) < 0.3]
        for station, k in self.assigned.items():
            for route in self.served.get(station, ()):
                if (route, station) in found or any(route in self.circle_routes(i) for i in self.clusters[k]["members"]):
                    continue
                tracks = [LineString(line) for line in self.track_lines.get(self.COLOR.get(route), [])]
                spots = [w for w in white if near(w, self.clusters[k]["center"]) < 15
                         and min((t.distance(Point(w)) for t in tracks), default=99) < 2]
                if spots:
                    found[(route, station)] = tuple(min(spots, key=lambda w: near(w, self.clusters[k]["center"])))
        return found

    def own_circle(self, route, station):
        """The center of `route`'s own marker at `station`: its circle, diamond or white part-time circle (for an express
        variant such as the 6X with no diamond there, its base route's circle), or None."""
        k = self.assigned.get(station)
        if k is None:
            return None
        if (route, station) in self.symbols:
            return np.asarray(self.symbols[(route, station)])
        members = self.clusters[k]["members"]
        own = [i for i in members if route in self.circle_routes(i)]
        if not own and len(route) == 2 and route.endswith("X"):
            # An express variant (6X, 7X, FX) with no diamond of its own here stands with its base route (the 6X on the
            # 6's circle), not on the first circle of its line's color (which may be another route's: the 4's, the B's).
            own = [i for i in members if route[0] in self.circle_routes(i)]
        return self.circles[own[0]]["center"] if own else None

    def anchor(self, route, station, toward):
        """Where a `route` train stands at `station` on its hop to or from the neighboring station `toward`: its own
        circle, or else the circle of a line that makes the same hop (whose track it borrows, like the late-night N on the
        R's at Jay St-MetroTech), or None."""
        own = self.own_circle(route, station)
        if own is not None:
            return own
        for other in self.routes_between.get((station, toward), []) + self.routes_between.get((toward, station), []):
            if other != route and (point := self.own_circle(other, station)) is not None:
                return point
        return None

    def through_point(self, route, station):
        """For a route that stops at `station` but has no circle there (the late-night 4 at the 6's stations, the Q at
        49 St): the point beside the station on its own line, or None if its line doesn't pass there.

        Its line is the track between the nearest stations before and after where it does have a circle of its own (the
        4's at 86 St and 125 St), so it keeps to that line all the way; working it out from the next stop instead, which
        may have no circle either, had the 4 zigzagging between the 4, 5 and 6's tracks. "Beside" means at most one line
        away from the station's nearest circle (20 map units: the 4 past the 5's line at the 6's stations, the E past the
        F's at Elmhurst Av), and so for every stop between those two circles: a train making local stops its line runs
        far from (the E at 36 St, Steinway St and 46 St) uses the local track all along that stretch
        (`borrowed_circle`)."""
        key = (route, station)
        if key not in self._through:
            self._through[key] = None
            k = self.assigned.get(station)
            if k is not None:
                center = np.asarray(self.clusters[k]["center"])

                def beside(track, s):
                    cluster = self.clusters[self.assigned[s]] if s in self.assigned else None
                    if cluster is None:
                        return True  # not on the map: nothing to be beside
                    spots = [self.circles[i]["center"] for i in cluster["members"]] or [cluster["center"]]
                    return min(track.distance(Point(p)) for p in spots) <= 20

                for before, after, between in self.own_circles_around(route, station):
                    track, followed = M.hop_line(before, after, self.track_lines.get(self.COLOR.get(route), []))
                    if not followed or not all(beside(track, s) for s in between):
                        continue
                    q = track.interpolate(track.project(Point(center)))
                    point = (q.x, q.y)
                    # A circle on this very track close by is where it stops: its own letter's (the R's at DeKalb Av,
                    # which the matching put in a group of its own), or the circle of the line whose track it shares
                    # (the late-night N there, on the R's track). A circle on a neighboring line (the C's, beside the
                    # late-night A at 50 St) is not on the track, so it doesn't count.
                    color = self.COLOR.get(route)

                    def is_mine(i):  # by the circle's letter: a line can pass under another's circle
                        return any(self.COLOR.get(r) == color for r in self.circle_routes(i))

                    near = [c["center"] for i, c in enumerate(self.circles) if is_mine(i)
                            and track.distance(Point(c["center"])) <= 3 and np.linalg.norm(np.asarray(c["center"]) - point) <= 15]
                    # Where its line passes under other lines' circles (the late-night 2 at Columbus Circle, under the
                    # A and C's), it would stand on one of theirs, or half on the line above (at 50 St, by the E's line):
                    # the station's circle of its own color instead (the 1's).
                    others = [c for i, c in enumerate(self.circles)
                              if not is_mine(i) and np.linalg.norm(np.asarray(c["center"]) - point) < 6]
                    if not near and (others or self.is_under(point, color)):
                        near = [self.circles[i]["center"] for i in self.clusters[k]["members"] if is_mine(i)]
                    if near:
                        point = tuple(min(near, key=lambda c: np.linalg.norm(np.asarray(c) - point)))
                    self._through[key] = point
                    break
        return self._through[key]

    def is_under(self, point, color, reach=8):
        """Whether a line of another color, drawn above the one of `color` at `point`, covers the spot or part of a bullet
        standing there (its middle within `reach` map units: half a line and half a bullet; the line alongside is 9.4 away).
        A line drawn below doesn't count: the D stands on its own track at 4 Av-9 St, where the F passes under it."""
        spot = Point(point)
        own = max((order for order, c, lines in self.strokes if c == color and any(l.distance(spot) <= 1.5 for l in lines)),
                  default=None)
        return own is not None and any(order > own and c != color and any(l.distance(spot) < reach for l in lines)
                                       for order, c, lines in self.strokes)

    def own_circles_around(self, route, station, stops=15):
        """(before, after, between): the route's own circles at the nearest stations on either side of `station` in each of
        its stop patterns, busiest first, within `stops` stops, and the stations between them (this one included)."""
        pairs = []
        for r, seq in self.sequences:
            if r != route or station not in seq:
                continue
            i = seq.index(station)
            def nearest_own(steps):  # its place in the sequence, and its circle as a plain (x, y), so pairs can be compared
                return next(((j, tuple(map(float, p))) for j in steps if (p := self.own_circle(route, seq[j])) is not None),
                            (None, None))
            (a, before) = nearest_own(range(i - 1, max(i - stops, 0) - 1, -1))
            (b, after) = nearest_own(range(i + 1, min(i + 1 + stops, len(seq))))
            if before is not None and after is not None and all(pair[:2] != (before, after) for pair in pairs):
                pairs.append((before, after, seq[a + 1:b]))
        return pairs

    def borrowed_circle(self, route, station):
        """For a route that stops at `station` on another line's track (the late-night E on the R's in Queens): that line's
        circle there, or None. The line is one that makes the same two hops, to the station and on from it (the late-night N
        at DeKalb Av goes on to Jay St like the R, not over the bridge like the Q), failing that one of them; one of its own
        color first (the F at the M's circles, not the R's), then the busiest."""
        for before, after in self.neighbors.get((route, station), []):
            hops = [self.routes_between.get(hop, []) for hop in ((before, station), (station, after))]
            # (A line's place there is its circle, or for the R at DeKalb Av, whose circle is in a group of its own, the
            # point it stands at on its own line.)
            place = {r: p for r in dict.fromkeys(hops[0] + hops[1]) if r != route
                     and (p := self.own_circle(r, station) if self.own_circle(r, station) is not None
                          else self.through_point(r, station)) is not None}
            lines = list(place)
            if lines:
                def order(r):  # makes both hops, then its own color, then busiest (each hop's list is busiest first)
                    ranks = [hop.index(r) if r in hop else 99 for hop in hops]
                    return (99 in ranks, self.COLOR.get(r) != self.COLOR.get(route), sum(ranks))
                return tuple(place[min(lines, key=order)])
        # The end of its run: the one hop it makes there.
        for r, seq in self.sequences:
            if r == route and station in (seq[0], seq[-1]) and len(seq) > 1:
                hop = (seq[0], seq[1]) if station == seq[0] else (seq[-2], seq[-1])
                for other in self.routes_between.get(hop, []):
                    if other != route and self.own_circle(other, station) is not None:
                        return self.own_circle(other, station)
        return None

    def station_point(self, route, station):
        """Where `route`'s train is drawn at `station`: its own circle; for a route that stops here without a circle,
        beside the station on its own line (`through_point`), or on the circle of the line whose track it uses
        (`borrowed_circle`); else the circle of a line of its color passing under it (falls back to the station's
        center)."""
        k = self.assigned.get(station)
        if k is None:
            return None
        own = self.own_circle(route, station)
        if own is not None:
            return own
        if route in self.served.get(station, ()):
            point = self.through_point(route, station)
            if point is None:
                point = self.borrowed_circle(route, station)
            if point is not None:
                return point
        members = self.clusters[k]["members"]
        own = [i for i in members if self.COLOR.get(route) in self.circles[i]["lines"]]
        # One lettered with a line of its color first (a rerouted 3 at Columbus Circle: the 1's): its line can also pass
        # under another line's circle (there, the A's).
        lettered = [i for i in own if any(self.COLOR.get(r) == self.COLOR.get(route) for r in self.circle_routes(i))]
        if own:
            return self.circles[(lettered or own)[0]]["center"]
        return self.clusters[k]["center"]

    CIRCLE_RADIUS = 4.1  # station circles are 8.2 map units across

    def station_extent(self, station):
        """Bounding box (xmin, ymin, xmax, ymax) around every circle drawn for `station`, or None if it isn't
        on the map. Used to frame focused views so a station's whole pill stays in view."""
        k = self.assigned.get(station)
        if k is None:
            return None
        pts = np.array([self.circles[i]["center"] for i in self.clusters[k]["members"]]
                       or [self.clusters[k]["center"]])  # a group of its own (manual fix) has no circles
        lo, hi = pts.min(axis=0) - self.CIRCLE_RADIUS, pts.max(axis=0) + self.CIRCLE_RADIUS
        return (lo[0], lo[1], hi[0], hi[1])

    def hop_line(self, route, a, b):
        """The track a `route` train follows from station a to station b: its own colored line, or, when it can't
        follow that (a rerouted train running on another line's tracks), the track of a route that normally runs
        between the two stations (`pair_line`); a straight line if neither works."""
        key = (route, a, b)
        if key not in self._hop_cache:
            pa, pb = self.station_point(route, a), self.station_point(route, b)
            if pa is None or pb is None:
                self._hop_cache[key] = (None, False)
            else:
                line, followed = M.hop_line(pa, pb, self.track_lines.get(self.COLOR.get(route), []))
                if not followed:
                    other = self.pair_line(a, b)
                    if other is not None:
                        line, followed = other, True
                self._hop_cache[key] = (line, followed)
        return self._hop_cache[key]

    def pair_line(self, a, b, via=True):
        """The track between neighboring stations a and b of the busiest route that normally runs from a to b along
        its own colored line; failing that (an express skipping a stop, e.g. the D from Grand St across the
        Manhattan Bridge to Atlantic Av, past DeKalb Av), two such stretches through one station in between; failing
        that too, the line of the busiest route that passes both on its way (the E from Kew Gardens to Parsons Blvd
        runs express on the F's line, past two of the F's stops). None if there is none of these."""
        key = ("pair", a, b, via)
        if key not in self._hop_cache:
            self._hop_cache[key] = None
            for r in self.routes_between.get((a, b), []):
                pa, pb = self.station_point(r, a), self.station_point(r, b)
                if pa is not None and pb is not None:
                    line, followed = M.hop_line(pa, pb, self.track_lines.get(self.COLOR.get(r), []))
                    if followed:
                        self._hop_cache[key] = line
                        break
            if self._hop_cache[key] is None and via:
                best = None
                for (x, c) in self.routes_between:
                    if x != a or (c, b) not in self.routes_between:
                        continue
                    first, second = self.pair_line(a, c, via=False), self.pair_line(c, b, via=False)
                    if first is not None and second is not None:
                        joined = LineString(M.without_reversals(list(first.coords) + list(second.coords)))
                        if best is None or joined.length < best.length:
                            best = joined
                ca, cb = (np.asarray(self.clusters[self.assigned[x]]["center"]) for x in (a, b))
                if best is not None and best.length <= 3 * np.linalg.norm(cb - ca) + 20:  # not a detour
                    self._hop_cache[key] = best
                else:
                    self._hop_cache[key] = self.passing_line(a, b)
        return self._hop_cache[key]

    def passing_line(self, a, b, stops=8):
        """The track from station a to station b along the line of the busiest route that stops at both, within `stops`
        stops of each other and in that order. None if no route does."""
        tried = set()
        for route, seq in self.sequences:
            if route in tried or a not in seq or b not in seq[seq.index(a) + 1:seq.index(a) + 1 + stops]:
                continue
            tried.add(route)
            pa, pb = self.station_point(route, a), self.station_point(route, b)
            if pa is None or pb is None:
                continue
            line, followed = M.hop_line(pa, pb, self.track_lines.get(self.COLOR.get(route), []))
            if followed:
                return line
        return None

    def out_of_order(self):
        """Places where a train would ride back over the track it just covered: stations matched to each other's circles
        (90 St, Junction Blvd and 103 St on the 7 were shuffled, and St George and Tompkinsville swapped, for weeks: every
        hop between them still followed its line, so nothing else noticed). [(route, before, station, after)], empty when
        every pattern of every route runs on in one direction."""
        found = []
        for route, seq in self.sequences:
            seq = [s for i, s in enumerate(seq) if s in self.assigned and (i == 0 or seq[i - 1] != s)]
            for a, b, c in zip(seq, seq[1:], seq[2:]):
                first, second = self.hop_line(route, a, b)[0], self.hop_line(route, b, c)[0]
                if first is None or second is None or (route, a, b, c) in found:
                    continue
                # The start of the second hop, 2 to 6 map units on, lies on the first: it turned back.
                if min(first.length, second.length) > 6 and all(first.distance(second.interpolate(d)) < 0.8 for d in (2, 4, 6)):
                    found.append((route, a, b, c))
        return found

    # ---- drawing ----
    def draw(self, ax, xlim=(0, PAGE_W), ylim=(0, MAP_H), theme="dark"):
        """Draw the map on a matplotlib axis (page coordinates, 1 unit = 1 pt on paper): black background (theme
        "dark") or the paper map's colors ("light")."""
        ax.set_xlim(*xlim)
        ax.set_ylim(*ylim)
        ax.set_facecolor("black" if theme == "dark" else S.LAND_LIGHT)
        ax.set_aspect("equal")
        ax.axis("off")
        fig = ax.figure
        bbox = ax.get_window_extent().transformed(fig.dpi_scale_trans.inverted())
        pts_per_unit = min(bbox.width * 72 / (xlim[1] - xlim[0]), bbox.height * 72 / (ylim[1] - ylim[0]))
        S.draw_official(ax, self.drawing, self.bullets, pts_per_unit, pts_per_unit, theme=theme)
        return pts_per_unit
