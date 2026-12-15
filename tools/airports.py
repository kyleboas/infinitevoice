#!/usr/bin/env python3
"""Build App/airports.tsv: airport name words -> controller accent.

Source: OurAirports airports.csv (public domain), https://ourairports.com/data/
  curl -sfLO https://davidmegginson.github.io/ourairports-data/airports.csv
  python3 tools/airports.py airports.csv > App/airports.tsv

Each line is "<words>\t<accent>". Keys are the airport's name (without words like
"International Airport"), every run of words inside it, and its city, so "Heathrow",
"London Heathrow" and "London" all find EGLL. A key shared by airports in different
countries goes to the country with the bigger airport, or is dropped on a tie.
An empty accent means a country we have no voices for (the menu's controller voice is used).
"""
import csv, re, sys, unicodedata

ACCENTS = {
    "US": "american", "PR": "american", "GU": "american", "VI": "american",
    "CA": "canadian", "GB": "british", "IM": "british", "JE": "british", "GG": "british", "GI": "british",
    "IE": "irish", "AU": "australian", "NZ": "new_zealand", "ZA": "south_african", "IN": "indian",
    "DE": "german", "AT": "german", "CH": "german", "LI": "german",
    "FR": "french", "BE": "french", "LU": "french", "MC": "french",
    "NL": "dutch", "ES": "spanish", "IT": "italian", "SM": "italian", "MT": "italian",
    "SE": "swedish", "NO": "swedish", "DK": "swedish", "FI": "swedish", "IS": "swedish",
    "JP": "japanese", "BR": "brazilian", "PT": "brazilian",
    "MX": "mexican", "AR": "mexican", "CL": "mexican", "CO": "mexican", "PE": "mexican", "VE": "mexican",
    "EC": "mexican", "BO": "mexican", "PY": "mexican", "UY": "mexican", "CR": "mexican", "PA": "mexican",
    "GT": "mexican", "HN": "mexican", "SV": "mexican", "NI": "mexican", "CU": "mexican", "DO": "mexican",
    "AE": "arab", "SA": "arab", "QA": "arab", "BH": "arab", "KW": "arab", "OM": "arab", "JO": "arab",
    "EG": "arab", "LB": "arab", "IQ": "arab", "SY": "arab", "YE": "arab", "MA": "arab", "DZ": "arab",
    "TN": "arab", "LY": "arab",
}
REGIONS = {"GB-SCT": "scottish", "GB-WLS": "welsh", "GB-NIR": "irish"}
RANK = {"large_airport": 3, "medium_airport": 2, "small_airport": 1}
GENERIC = set("""international intl airport airfield aerodrome aeroporto aeropuerto aeroport aéroport flughafen
regional municipal county national airstrip airpark air base field strip landing the of de del la le do da
city metropolitan heliport""".split())
GENERIC_KEYS = GENERIC | set("""north south east west new saint san santa st port lake river valley mount
island islands bay fort""".split())

def words(s):
    s = unicodedata.normalize("NFKD", s).encode("ascii", "ignore").decode().lower()
    return re.findall(r"[a-z0-9']+", s)

best = {}   # key -> (rank, accent or None for a tie)
for r in csv.DictReader(open(sys.argv[1], encoding="utf-8")):
    rank = RANK.get(r["type"])
    if not rank or len(r["icao_code"] or r["gps_code"]) != 4:
        continue
    accent = REGIONS.get(r["iso_region"]) or ACCENTS.get(r["iso_country"], "")
    name = [w for w in words(r["name"]) if w not in GENERIC]
    keys = {" ".join(name[i:j]) for i in range(len(name)) for j in range(i + 1, min(len(name), i + 3) + 1)}
    keys.add(" ".join(words(r["municipality"])))
    for k in keys:
        if len(k) < 4 or k in GENERIC_KEYS or k.isdigit():
            continue
        old = best.get(k)
        if old is None or rank > old[0]:
            best[k] = (rank, accent)
        elif rank == old[0] and old[1] is not None and old[1] != accent:
            best[k] = (rank, None)

for k in sorted(best):
    rank, accent = best[k]
    if accent is not None:
        print(f"{k}\t{accent}")
