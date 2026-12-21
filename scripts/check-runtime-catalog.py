#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
"""Validate a dependency-only catalog promotion and verify new archive assets."""
import argparse
import hashlib
import json
from pathlib import Path
import io
import re
import subprocess
import tarfile
import zipfile
import time
import urllib.parse
import urllib.request

LIMIT = 1 << 20
STRICT, TOLERANT = "macgacha-runtime-v1", "macgacha-runtime-v2"
WINE_1120_PROFILES = {"d3dmetal-wine11.20-gptk4.0b3", "d3dmetal-wine11.20mg1.0-gptk4.0b3"}
WINE_1122_SURROUND_PROFILES = {"d3dmetal-wine11.22mg1.0-gptk4.0b3"}
HELPERS = {"jadeite", "steamShim", "crypt32Fix", "surroundAudio", "genshinFps"}
PREFIX = {"steamShim": "steam-shim", "crypt32Fix": "crypt32-fix", "surroundAudio": "surround-audio", "genshinFps": "genshin-fps-unlock"}

def require(condition, message):
    if not condition: raise ValueError(message)

def read(path):
    data = Path(path).read_bytes()
    require(len(data) <= LIMIT, "Catalog exceeds 1 MiB")
    return json.loads(data)

def indexed(items, key):
    result = {item[key]: item for item in items}
    require(len(result) == len(items), "Duplicate identity")
    return result

def https(value):
    url = urllib.parse.urlsplit(value)
    return url.scheme == "https" and bool(url.hostname) and not url.username and not url.password

def publication_state(releases):
    published = [r for r in releases if not r.get("draft", False)]
    has_asset = lambda r: any(a.get("name") == "runtime-catalog.json" for a in r.get("assets", []))
    snapshots = [(int(m[1]), r) for r in published
                 if (m := re.fullmatch(r"runtime-catalog-v1-r([0-9]+)", r.get("tag_name", "")))]
    complete = [(revision, r) for revision, r in snapshots if has_asset(r)]
    return {
        "channelHasAsset": any(r.get("tag_name") == "runtime-catalog-v1" and has_asset(r) for r in published),
        "latestCompleteSnapshot": max(complete, key=lambda pair: pair[0])[1]["tag_name"] if complete else None,
        "highestRevision": max((revision for revision, _ in snapshots), default=0),
    }

def latest_previous(candidates):
    if not candidates: return None
    greatest = max(c["revision"] for c in candidates)
    current = [c for c in candidates if c["revision"] == greatest]
    require(all(c == current[0] for c in current), "Conflicting published catalog revision")
    return current[0]

def compatible_layout(component, compiled):
    return (component["kind"] == compiled["kind"]
            and (component["sourceMode"] == compiled["sourceMode"]
                 or component["kind"] == "d3dmetal" and component["sourceMode"] == "patchedDownload"
                 and compiled["sourceMode"] == "download")
            and component.get("consent") == compiled.get("consent")
            and component["license"]["redistributable"] == compiled["license"]["redistributable"]
            and (component.get("rootPath") is None) == (compiled.get("rootPath") is None)
            and component.get("wineBinary") == compiled.get("wineBinary")
            and component.get("overlay", []) == compiled.get("overlay", []))

def ranked(value, tolerant):
    """Recommendations from newest to oldest. Only the tolerant contract may list several."""
    values = value if tolerant and isinstance(value, list) else [value]
    require(0 < len(values) <= 8 and all(isinstance(v, str) for v in values) and len(set(values)) == len(values), "Invalid recommendation list")
    return values

def validate(catalog, baseline, previous=None, resume_identical=False):
    """`baseline` is the manifest of the newest app. Older apps pass over entries they do not support."""
    contract = catalog["clientContract"]
    require(catalog["schemaVersion"] == 1 and contract in {STRICT, TOLERANT}, "Unsupported catalog contract")
    tolerant = contract == TOLERANT
    require(not (previous and previous["clientContract"] == TOLERANT and not tolerant), "Catalog contract regressed")
    require(type(catalog["revision"]) is int and 0 < catalog["revision"] < 2**64, "Invalid revision")
    require(len(json.dumps(catalog).encode()) <= LIMIT, "Catalog exceeds 1 MiB")
    manifest = catalog["manifest"]
    require(manifest["schemaVersion"] == 3, "Unsupported manifest schema")
    components = indexed(manifest["components"], "id")
    bundles = indexed(manifest["bundles"], "id")
    for identity, bundle in bundles.items():
        require(identity.startswith(bundle["backend"] + "-"), "Bundle ID must start with its backend")
    # The app installs into case-insensitive folders and rejects the whole catalog on a collision.
    require(len({(c["kind"], c["version"].lower()) for c in components.values()}) == len(components)
            and len({i.lower() for i in bundles}) == len(bundles), "Identities differ only by case")
    require(len(components) <= 256 and len(bundles) <= 64, "Catalog count exceeds limit")
    bindings = indexed(catalog["bundleBindings"], "bundleID")
    helpers = indexed(catalog["helperBindings"], "componentID")
    baseline_bundles = indexed(baseline["bundles"], "id")
    require(set(catalog["recommendedBundles"]) == {b["backend"] for b in baseline["bundles"]}, "Incomplete bundle recommendations")
    require(set(catalog["recommendedHelpers"]) == {c["kind"] for c in baseline["components"] if c["kind"] in HELPERS}, "Incomplete helper recommendations")
    require(set(bindings) == set(bundles), "Missing bundle compatibility binding")
    require(set(helpers) == {c["id"] for c in components.values() if c["kind"] in HELPERS}, "Missing helper compatibility binding")
    for entry in [*components.values(), *bundles.values()]:
        requires = entry.get("requires", [])
        require("requires" not in entry or tolerant and requires and isinstance(requires, list) and len(set(requires)) == len(requires)
                and all(isinstance(r, str) and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,63}", r) for r in requires), "Invalid capability requirement")
    for component in components.values():
        kind, version = component["kind"], component["version"]
        require(any(compatible_layout(component, c) for c in baseline["components"]), "Unsupported component layout")
        require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", version) is not None, "Unsafe version")
        require(component["id"] == PREFIX.get(kind, kind) + "-" + version, "Invalid component identity")
        require(https(component["license"]["url"]), "License URL must be HTTPS")
        if component["sourceMode"] in {"download", "patchedDownload"}:
            digest = component["sha256"]
            require(https(component["url"]) and digest["algorithm"] == "sha256"
                    and re.fullmatch(r"[0-9a-f]{64}", digest["hex"]) is not None, "Download must have HTTPS and SHA256")
            require(component["archive"] in {"zip", "tar.gz", "tar.xz"}, "Unsupported archive format")
            require(type(component["size"]) is int and 0 < component["size"] <= 16 << 30, "Invalid archive size")
            require(type(component["installedSize"]) is int and 0 <= component["installedSize"] <= 64 << 30, "Invalid installed size")
        patch = component.get("patch")
        require((patch is not None) == (kind == "d3dmetal" and component["sourceMode"] == "patchedDownload"),
                "Patch archive requires patched D3DMetal download")
        if patch is not None:
            require(https(patch["url"]) and patch["sha256"]["algorithm"] == "sha256"
                    and re.fullmatch(r"[0-9a-f]{64}", patch["sha256"]["hex"]) is not None,
                    "Patch archive must have HTTPS and SHA256")
            require(patch["archive"] in {"zip", "tar.gz", "tar.xz"}, "Unsupported patch archive format")
            require(type(patch["size"]) is int and 0 < patch["size"] <= 16 << 30
                    and type(patch["installedSize"]) is int and 0 <= patch["installedSize"] <= 64 << 30,
                    "Invalid patch archive size")
            helper = patch["helperSha256"]
            require(helper["algorithm"] == "sha256" and re.fullmatch(r"[0-9a-f]{64}", helper["hex"]) is not None, "Invalid patch helper digest")
            # Apps up to 0.5.1 read the strict contract and accept only this helper.
            require(tolerant or helper["hex"] == "efe97f47e0fa110d27402a5d064beed024df872979fc2ddcce4a4237e91477e9",
                    "Unsupported D3DMetal patch helper")
    for identity, bundle in bundles.items():
        profile = bindings[identity]["profileID"]
        require(profile in baseline_bundles, "Unknown compiled compatibility profile")
        original = baseline_bundles[profile]
        require(bundle["backend"] == original["backend"] and bundle.get("environment", {}) == original.get("environment", {}), "Profile behavior changed")
        require(all(c in components for c in bundle["components"]), "Missing bundle component")
        selected = [components[c] for c in bundle["components"]]
        expected = [next(c for c in baseline["components"] if c["id"] == i) for i in original["components"]]
        require([c["kind"] for c in selected] == [c["kind"] for c in expected], "Bundle component kinds changed")
        for component in selected:
            require(any(compatible_layout(component, c) for c in expected), "Unsupported bundle component layout")
    for identity, binding in helpers.items():
        require(binding["profileIDs"] and len(binding["profileIDs"]) <= 64
                and len(set(binding["profileIDs"])) == len(binding["profileIDs"])
                and all(p in baseline_bundles for p in binding["profileIDs"]), "Unknown helper profile")
        if components[identity]["kind"] in {"surroundAudio", "crypt32Fix"}:
            profiles = (WINE_1122_SURROUND_PROFILES if identity.startswith("surround-audio-wine-11.22-") else WINE_1120_PROFILES)
            require(set(binding["profileIDs"]) <= profiles, "ABI-specific helper profile changed")
    bundle_choices = {k: ranked(v, tolerant) for k, v in catalog["recommendedBundles"].items()}
    helper_choices = {k: ranked(v, tolerant) for k, v in catalog["recommendedHelpers"].items()}
    for backend, identities in bundle_choices.items():
        require(all(i in bundles and bundles[i]["backend"] == backend for i in identities), "Invalid bundle recommendation")
    for kind, identities in helper_choices.items():
        require(all(i in helpers and components[i]["kind"] == kind for i in identities), "Invalid helper recommendation")
    for bundle_id in (i for identities in bundle_choices.values() for i in identities):
        profile = bindings[bundle_id]["profileID"]
        for kind, identities in helper_choices.items():
            applicable = kind not in {"surroundAudio", "crypt32Fix"} or profile in WINE_1120_PROFILES or (
                kind == "surroundAudio" and profile in WINE_1122_SURROUND_PROFILES)
            # New compiled profiles can extend app-owned helper compatibility
            # without rewriting immutable historical remote bindings.
            def fits(helper_id):
                return profile in helpers[helper_id]["profileIDs"] or kind not in {"surroundAudio", "crypt32Fix"} and any(
                    c["id"] == helper_id and c["kind"] == kind for c in baseline["components"])
            newest = bundle_id == bundle_choices[bundles[bundle_id]["backend"]][0]
            require(not applicable or (fits(identities[0]) if newest else any(map(fits, identities))), "Incompatible recommended helper")
    for old in [baseline] + ([previous["manifest"]] if previous else []):
        for field, values in [("components", components), ("bundles", bundles)]:
            for item in old[field]: require(values.get(item["id"]) == item, "Historical identity removed or changed")
    if previous:
        identical_retry = resume_identical and catalog == previous
        require(catalog["revision"] > previous["revision"] or identical_retry, "Revision must increase or exactly match a published retry")
        for field, key in [("bundleBindings", "bundleID"), ("helperBindings", "componentID")]:
            current = indexed(catalog[field], key)
            for item in previous[field]: require(current.get(item[key]) == item, "Historical compatibility binding changed")

class HTTPSRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, message, headers, newurl):
        require(https(newurl), "Unsafe asset redirect")
        return super().redirect_request(request, fp, code, message, headers, newurl)

def verify_consent_asset(component):
    # Do not download Apple's payload in CI without the user's consent flow.
    # GitHub's stored-asset digest verifies the pin without fetching the binary.
    url = urllib.parse.urlsplit(component["url"])
    parts = url.path.strip("/").split("/")
    require(url.scheme == "https" and url.netloc == "github.com" and not url.query and not url.fragment
            and len(parts) == 6 and parts[2:4] == ["releases", "download"], "Consent asset needs a GitHub release descriptor")
    owner, repository, _, _, tag, name = [urllib.parse.unquote(p) for p in parts]
    require(re.fullmatch(r"[A-Za-z0-9_.-]+", owner) and re.fullmatch(r"[A-Za-z0-9_.-]+", repository), "Invalid release repository")
    endpoint = f"repos/{owner}/{repository}/releases/tags/{urllib.parse.quote(tag, safe='')}"
    result = subprocess.run(["gh", "api", endpoint], check=True, capture_output=True, text=True, timeout=60)
    assets = json.loads(result.stdout)["assets"]
    asset = next((a for a in assets if a.get("name") == name and a.get("browser_download_url") == component["url"]), None)
    require(asset is not None and asset.get("state") == "uploaded" and asset.get("size") == component["size"]
            and asset.get("digest") == "sha256:" + component["sha256"]["hex"], "Consent asset digest or size unavailable/mismatched")

def verify_patch_helper(patch, opener):
    """The patch archive holds no Apple files, so it can be read here. A wrong helper digest would fail every install."""
    request = urllib.request.Request(patch["url"], headers={"User-Agent": "MacGacha-Catalog-Validator", "Accept-Encoding": "identity"})
    with opener.open(request, timeout=30) as response:
        require(response.status == 200, "Patch request failed")
        data = response.read(min(patch["size"], 64 << 20) + 1)
    require(len(data) == patch["size"] and hashlib.sha256(data).hexdigest() == patch["sha256"]["hex"], "Patch digest or size mismatch")
    if patch["archive"] == "zip":
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            files = {i.filename: archive.read(i) for i in archive.infolist() if not i.is_dir()}
    else:
        with tarfile.open(fileobj=io.BytesIO(data)) as archive:
            files = {m.name.removeprefix("./"): archive.extractfile(m).read() for m in archive.getmembers() if m.isfile()}
    helper = files.get("prepare-d3dmetal-runtime")
    require(helper is not None and files.get("libD3DMetalSidecar.dylib"), "Patch archive is incomplete")
    require(hashlib.sha256(helper).hexdigest() == patch["helperSha256"]["hex"], "Patch helper digest mismatch")

def verify_assets(catalog, baseline, previous):
    known = {c["id"]: c for c in (previous["manifest"] if previous else baseline)["components"]}
    opener = urllib.request.build_opener(HTTPSRedirect())
    for component in catalog["manifest"]["components"]:
        if component["sourceMode"] not in {"download", "patchedDownload"} or known.get(component["id"]) == component: continue
        if component.get("consent"):
            verify_consent_asset(component)
            if component.get("patch"):
                verify_consent_asset(component["patch"])
                verify_patch_helper(component["patch"], opener)
            print("Verified release descriptor", component["id"])
            continue
        digest, count, deadline = hashlib.sha256(), 0, time.monotonic() + 1200
        request = urllib.request.Request(component["url"], headers={"User-Agent": "MacGacha-Catalog-Validator", "Accept-Encoding": "identity"})
        with opener.open(request, timeout=30) as response:
            require(response.status == 200, "Asset request failed")
            while data := response.read(1 << 20):
                require(time.monotonic() < deadline, "Asset verification timed out")
                count += len(data)
                require(count <= component["size"], "Asset exceeds pinned size")
                digest.update(data)
        require(count == component["size"] and digest.hexdigest() == component["sha256"]["hex"], "Asset digest or size mismatch")
        print("Verified", component["id"])

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("catalog", type=Path)
    parser.add_argument("--baseline", type=Path, default=Path("App/Resources/runtime-manifest.json"))
    parser.add_argument("--previous", type=Path, action="append", default=[])
    parser.add_argument("--resume-identical", action="store_true")
    parser.add_argument("--verify-assets", action="store_true")
    parser.add_argument("--publication-index", type=Path)
    args = parser.parse_args()
    catalog, baseline = read(args.catalog), read(args.baseline)
    previous = latest_previous([read(path) for path in args.previous])
    validate(catalog, baseline, previous, resume_identical=args.resume_identical)
    if args.publication_index:
        pages = json.loads(args.publication_index.read_text())
        state = publication_state([release for page in pages for release in page])
        require(catalog["revision"] >= state["highestRevision"], "A newer catalog snapshot already exists")
        print(json.dumps(state))
        return
    if args.verify_assets: verify_assets(catalog, baseline, previous)
    print("Runtime catalog validated, revision", catalog["revision"])

if __name__ == "__main__": main()
