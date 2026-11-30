"""Prints what matters from a macOS crash report (.ips): why it crashed and where.
Usage: python3 scripts/crash.py <report.ips>"""
import json, sys

text = open(sys.argv[1], errors="replace").read()
head, _, body = text.partition("\n")
try:
    report = json.loads(body)
except Exception as error:  # not the usual shape: show the start of it
    print(text[:3000])
    sys.exit(0)
print("crash:", json.loads(head).get("app_version"), report.get("exception"), report.get("termination", {}).get("indicator"))
images = report.get("usedImages", [])
for thread in report.get("threads", []):
    if not thread.get("triggered"):
        continue
    print("crashed thread:", thread.get("name") or thread.get("queue") or thread.get("id"))
    for frame in thread.get("frames", [])[:40]:
        image = images[frame["imageIndex"]].get("name", "?") if frame.get("imageIndex", -1) < len(images) else "?"
        print("  ", image, frame.get("symbol", "?"), "+", frame.get("symbolLocation", ""))
