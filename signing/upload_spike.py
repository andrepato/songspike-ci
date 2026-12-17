#!/usr/bin/env python3
"""SongSpike TestFlight upload + visibility finalizer (ASC API).

Flow (per the local-xtool-ios-testflight-release skill):
  upload <ipa>   create buildUpload -> buildUploadFile -> PUT chunks ->
                 PATCH uploaded=true with MD5 checksum; prints buildUpload
                 + file ids. Then poll for the processed build.
  finalize <build-id>
                 PATCH usesNonExemptEncryption=false, assign the build to
                 the app's internal beta group, ensure Andre's per-app
                 tester record exists in that group, and print the
                 API-verified end state (processingState,
                 internalBuildState, group membership, tester state).

Credentials come from asc_spike.py (same ASC API key); nothing is printed
except API responses.
"""
import hashlib
import json
import sys
import time
import urllib.request

sys.path.insert(0, __file__.rsplit("/", 1)[0])
from asc_spike import req  # noqa: E402  (provides req(method, path, body))

APP_ID = "6835599455"
VERSION = "1.0.0"
BUILD = "29"
TESTER_EMAIL = "andre.pato@gmail.com"
TESTER_FIRST = "André"
TESTER_LAST = "Oliveira"


def upload(ipa_path: str):
    import os
    size = os.path.getsize(ipa_path)
    name = ipa_path.rsplit("/", 1)[-1]
    st, up = req("POST", "/v1/buildUploads", {"data": {
        "type": "buildUploads",
        "attributes": {"cfBundleShortVersionString": VERSION,
                       "cfBundleVersion": BUILD, "platform": "IOS"},
        "relationships": {"app": {"data": {"type": "apps", "id": APP_ID}}}}})
    print("buildUpload:", st, json.dumps(up)[:400])
    if st not in (200, 201):
        sys.exit("buildUpload creation failed")
    upload_id = up["data"]["id"]

    st, f = req("POST", "/v1/buildUploadFiles", {"data": {
        "type": "buildUploadFiles",
        "attributes": {"fileName": name, "fileSize": size,
                       "assetType": "ASSET", "uti": "com.apple.ipa"},
        "relationships": {"buildUpload": {"data": {
            "type": "buildUploads", "id": upload_id}}}}})
    print("buildUploadFile:", st, json.dumps(f)[:300])
    if st not in (200, 201):
        sys.exit("buildUploadFile creation failed")
    file_id = f["data"]["id"]
    ops = f["data"]["attributes"]["uploadOperations"]
    print(f"{len(ops)} upload operations")

    md5 = hashlib.md5()
    with open(ipa_path, "rb") as fh:
        for op in ops:
            fh.seek(op["offset"])
            chunk = fh.read(op["length"])
            r = urllib.request.Request(op["url"], data=chunk, method=op["method"])
            for h in op.get("requestHeaders", []):
                r.add_header(h["name"], h["value"])
            with urllib.request.urlopen(r) as resp:
                assert resp.status in (200, 201, 204), resp.status
    with open(ipa_path, "rb") as fh:
        for block in iter(lambda: fh.read(1 << 20), b""):
            md5.update(block)
    digest = md5.hexdigest()

    st, done = req("PATCH", f"/v1/buildUploadFiles/{file_id}", {"data": {
        "type": "buildUploadFiles", "id": file_id,
        "attributes": {"uploaded": True, "sourceFileChecksums": {
            "file": {"hash": digest, "algorithm": "MD5"}}}}})
    print("commit:", st, json.dumps(done)[:300])
    if st not in (200, 201):
        sys.exit("commit failed")
    print("UPLOAD_COMMITTED", upload_id, file_id)


def find_build():
    st, builds = req("GET", f"/v1/builds?filter[app]={APP_ID}"
                             f"&filter[version]={BUILD}&limit=5"
                             "&sort=-uploadedDate")
    if st != 200 or not builds.get("data"):
        return None
    return builds["data"][0]


def poll(timeout_s=1800):
    # A rejected upload (e.g. 90171, dSYM Symbols/ in the IPA —
    # Build 23, 2026-12-13) may never create a build record, so
    # "no record yet" must be printed, not silently looped over:
    # that silence masked the rejection for ~45 minutes.
    t0 = time.time()
    while time.time() - t0 < timeout_s:
        b = find_build()
        elapsed = int(time.time() - t0)
        if b:
            state = b["attributes"].get("processingState")
            print(f"[{elapsed}s] processingState:", state,
                  "build id:", b["id"], flush=True)
            if state in ("VALID", "INVALID"):
                print(json.dumps(b["attributes"], indent=1)[:1200])
                return b
        else:
            print(f"[{elapsed}s] no build record for build {BUILD} yet "
                  "— still processing, or the upload was rejected "
                  "before a record existed (check for 90171 / "
                  "Symbols in the IPA)", flush=True)
        time.sleep(30)
    sys.exit(f"poll timed out after {timeout_s}s with no VALID/INVALID "
             f"state for build {BUILD} — treat as a likely rejected "
             "upload, not as 'still processing'; check the IPA is "
             "Payload-only and query ASC directly")


def finalize(build_id: str):
    st, r = req("PATCH", f"/v1/builds/{build_id}", {"data": {
        "type": "builds", "id": build_id,
        "attributes": {"usesNonExemptEncryption": False}}})
    print("export compliance PATCH:", st, json.dumps(r)[:300])

    st, groups = req("GET", f"/v1/apps/{APP_ID}/betaGroups?limit=20")
    internal = [g for g in groups["data"]
                if g["attributes"].get("isInternalGroup")]
    if not internal:
        sys.exit(f"no internal beta group found: {json.dumps(groups)[:400]}")
    group = internal[0]
    gid = group["id"]
    print("internal group:", group["attributes"].get("name"), gid)

    st, r = req("POST", f"/v1/betaGroups/{gid}/relationships/builds",
                {"data": [{"type": "builds", "id": build_id}]})
    print("assign build to group:", st, json.dumps(r)[:200])

    st, testers = req("GET", f"/v1/betaGroups/{gid}/betaTesters?limit=50")
    mine = [t for t in testers.get("data", [])
            if t["attributes"].get("email") == TESTER_EMAIL]
    if not mine:
        st, r = req("POST", "/v1/betaTesters", {"data": {
            "type": "betaTesters",
            "attributes": {"firstName": TESTER_FIRST, "lastName": TESTER_LAST,
                           "email": TESTER_EMAIL},
            "relationships": {"betaGroups": {"data": [
                {"type": "betaGroups", "id": gid}]}}}})
        print("create tester:", st, json.dumps(r)[:300])
        mine = [r["data"]] if st in (200, 201) else []
    for t in mine:
        print("tester:", t["attributes"].get("email"),
              t["attributes"].get("state"), t["id"])

    st, b = req("GET", f"/v1/builds/{build_id}")
    attrs = b["data"]["attributes"]
    print("FINAL build:", json.dumps({k: attrs.get(k) for k in (
        "version", "processingState", "usesNonExemptEncryption",
        "internalBuildState", "externalBuildState", "expired")}, indent=1))
    st, gb = req("GET", f"/v1/betaGroups/{gid}/builds?limit=10")
    ids = [x["id"] for x in gb.get("data", [])]
    print("build in group builds list:", build_id in ids)


if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "upload":
        upload(sys.argv[2])
    elif cmd == "poll":
        poll()
    elif cmd == "finalize":
        finalize(sys.argv[2])
    else:
        print("usage: upload <ipa> | poll | finalize <build-id>")
