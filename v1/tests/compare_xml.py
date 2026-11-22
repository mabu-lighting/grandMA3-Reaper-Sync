"""Vergleicht Struktur/Attribute des Plugin-XML mit einem echten grandMA3-Timecode-Export."""
import sys, xml.etree.ElementTree as ET
gen = ET.parse(sys.argv[1]).getroot()
ref = ET.parse(sys.argv[2]).getroot()
def paths(root):
    out = {}
    def walk(e, p):
        p = p + "/" + e.tag
        out.setdefault(p, set()).update(e.attrib.keys())
        for c in e: walk(c, p)
    walk(root, "")
    return out
g, r = paths(gen), paths(ref)
ok = True
for p, attrs in sorted(g.items()):
    if p not in r:
        print("Pfad fehlt im MA-Export:", p); ok = False; continue
    extra = attrs - r[p]
    if extra: print("Attribute, die MA so nicht exportiert:", p, sorted(extra)); ok = False
    missing = r[p] - attrs
    if missing: print("  (weggelassen, MA setzt Default):", p.split("/")[-1], sorted(missing))
st = [e.get("Status") for e in gen.iter("RealtimeCmd")]
print("Events:", len(st), "On:", st.count("On"), "Off:", st.count("Off"))
print("STRUKTUR OK" if ok else "STRUKTUR ABWEICHEND")
sys.exit(0 if ok else 1)
