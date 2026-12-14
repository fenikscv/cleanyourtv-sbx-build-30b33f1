"""Query OSV for public dependency versions only. Block APK publishing on runtime hits."""
import json
import re
import sys
import urllib.request
from pathlib import Path
from xml.etree import ElementTree as ET

path = Path(sys.argv[1])
root = ET.parse(path / "verification-metadata.xml").getroot()
versions = {
    (c.attrib["group"] + ":" + c.attrib["name"], c.attrib["version"])
    for c in root.findall(".//{*}component")
}
runtime = {
    tuple(line.rsplit(":", 1))
    for line in (path / "runtime-coordinates.txt").read_text().splitlines()
    if re.fullmatch(r"[\w.-]+:[\w.-]+:[\w.+-]+", line) and not line.startswith("tvhome:")
}
if not any(name == "androidx.recyclerview:recyclerview" for name, _ in runtime):
    sys.exit("Runtime inventory is incomplete")
pairs = sorted(versions | runtime)
results = []
for offset in range(0, len(pairs), 100):
    batch = pairs[offset:offset + 100]
    payload = {"queries": [
        {"package": {"ecosystem": "Maven", "name": name}, "version": version}
        for name, version in batch
    ]}
    request = urllib.request.Request(
        "https://api.osv.dev/v1/querybatch",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        answers = json.load(response)["results"]
    if len(batch) != len(answers):
        sys.exit("Incomplete OSV result")
    for pair, answer in zip(batch, answers):
        results.append({
            "name": pair[0], "version": pair[1],
            "runtime": pair in runtime,
            "advisories": [v["id"] for v in answer.get("vulns", [])],
        })
(path / "osv-audit.json").write_text(json.dumps(results, indent=2) + "\n")
if any(item["runtime"] and item["advisories"] for item in results):
    sys.exit("OSV reports advisories for resolved runtime packages; APK publishing withheld")
