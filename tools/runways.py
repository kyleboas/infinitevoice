#!/usr/bin/env python3
"""Build App/runways.tsv: what the AI controller and Unicom traffic need to know about each airport.

Source: OurAirports airports.csv and runways.csv (public domain), https://ourairports.com/data/
  python3 tools/runways.py airports.csv runways.csv > App/runways.tsv

Each line is "<codes>\t<name>\t<accent>\t<1 if airlines fly there>\t<lat>\t<lon>\t<runways>". Codes are
separated by spaces; so are runway ends, which come in pairs (the two ends of one runway), each
"<end>:<true heading>:<length ft>", then ":<lat>:<lon>:<elevation ft>:<displaced threshold ft>" where known.
"""
import csv, math, os, re, sys
from collections import defaultdict

# The accents, from airports.py (which runs as a script, so only its tables are taken).
src = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "airports.py")).read()
tables = {}
exec(re.search(r"^ACCENTS = \{.*?^REGIONS = .*?$", src, re.S | re.M).group(), tables)

def number(text):
    try:
        return float(text)
    except ValueError:
        return None


runways, closed = defaultdict(list), defaultdict(list)
for r in csv.DictReader(open(sys.argv[2], encoding="utf-8")):
    into = closed if r["closed"] == "1" else runways
    length = int(number(r["length_ft"]) or 0)
    names = [re.fullmatch(r"0?(\d{1,2})([LRC]?)", r[e + "_ident"].strip().upper()) for e in ("le", "he")]
    if not all(m and 1 <= int(m[1]) <= 36 for m in names):
        continue
    at = [(number(r[e + "_latitude_deg"]), number(r[e + "_longitude_deg"])) for e in ("le", "he")]
    placed = None not in at[0] + at[1] and at[0] != at[1]
    if placed:   # the heading from one end to the other is more exact than the published one
        north = at[1][0] - at[0][0]
        east = (at[1][1] - at[0][1]) * math.cos(math.radians(at[0][0]))
        course = math.degrees(math.atan2(east, north)) % 360
        measured = math.hypot(north, east) * 60 * 6076.1
        # Ends that don't fit the runway's name (allowing 40 degrees of magnetic variation) or length are wrong.
        off = abs((course - int(names[0][1]) * 10 + 180) % 360 - 180)
        placed = off < 50 and (not length or 0.7 < measured / length < 1.4)
        length = length or round(measured)
    ends = []
    for i, e in enumerate(("le", "he")):
        heading = (course + 180 * i) % 360 if placed else number(r[e + "_heading_degT"])
        if heading is None:
            heading = int(names[i][1]) * 10 % 360
        end = f"{int(names[i][1]):02d}{names[i][2]}:{heading:.1f}:{length}"
        if placed:
            elevation = number(r[e + "_elevation_ft"])
            end += (f":{at[i][0]:.5f}:{at[i][1]:.5f}:{'' if elevation is None else round(elevation)}"
                    f":{round(number(r[e + '_displaced_threshold_ft']) or 0)}")
        ends.append(end)
    into[r["airport_ident"]].append((length, " ".join(ends)))

DROP = r"(?i)\b(international|intl|regional|municipal|county|airport|airfield|aerodrome|airstrip|airpark|air base|memorial|flughafen|a[eé]roport|aeropuerto|aeroporto)\b"
for a in csv.DictReader(open(sys.argv[1], encoding="utf-8")):
    ends = runways.get(a["ident"]) or closed.get(a["ident"])   # the game still has some closed airports
    if not ends or a["type"] not in ("large_airport", "medium_airport", "small_airport"):
        continue
    codes = list(dict.fromkeys(c for c in (a["ident"], a["icao_code"], a["gps_code"]) if re.fullmatch(r"[A-Z0-9]{3,4}", c)))
    if not codes:
        continue
    name = re.sub(r"\(.*?\)", "", a["name"]).split("/")[0]
    name = re.sub(r"\s+", " ", re.sub(DROP, "", name)).strip(" -,.")
    name = re.sub(r" +", " ", re.sub(r"[,\t–-]+", " ", name)).strip() or a["municipality"]
    if not name:
        continue
    longest = max(l for l, _ in ends)
    accent = tables["REGIONS"].get(a["iso_region"]) or tables["ACCENTS"].get(a["iso_country"], "")
    airlines = a["scheduled_service"] == "yes" and a["type"] != "small_airport" and longest >= 5500
    field = number(a["elevation_ft"])   # for runway ends without an elevation of their own
    ends = [re.sub(r"(:-?[\d.]+:-?[\d.]+:)(?=:)", lambda m: m[1] + str(round(field or 0)), e) for _, e in ends]
    print(" ".join(codes), name, accent, int(airlines), f"{float(a['latitude_deg']):.4f}", f"{float(a['longitude_deg']):.4f}",
          " ".join(ends), sep="\t")
