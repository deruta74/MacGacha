#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
"""Offline regression checks for catalog publication policy."""
import copy
import hashlib
import io
import importlib.util
import json
import re
import subprocess
import tarfile
import tempfile
from pathlib import Path
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("catalog", ROOT / "scripts/check-runtime-catalog.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

class CatalogPublicationTests(unittest.TestCase):
    def test_bundle_ids_cannot_overlap_editions_or_wine_profiles(self):
        for identity in ["profile2-dxmt-v1", "Profile9-dxmt-v1", "cn-profile2-dxmt-v1", "cn-dxmt-v1"]:
            candidate = copy.deepcopy(self.catalog)
            candidate["manifest"]["bundles"][0]["id"] = identity
            with self.assertRaisesRegex(ValueError, "must start with its backend"):
                module.validate(candidate, self.baseline)

    def test_surround_abi_scopes_cannot_cross_wine_versions(self):
        for identity, wrong_profile in [
            ("surround-audio-wine-11.22-1", "d3dmetal-wine11.20mg1.0-gptk4.0b3"),
            ("surround-audio-wine-11.20-3", "d3dmetal-wine11.22mg1.0-gptk4.0b3"),
            ("crypt32-fix-wine-11.20-2", "d3dmetal-wine11.22mg1.0-gptk4.0b3"),
        ]:
            candidate = copy.deepcopy(self.catalog)
            binding = next(b for b in candidate["helperBindings"] if b["componentID"] == identity)
            binding["profileIDs"] = [wrong_profile]
            with self.assertRaises(ValueError): module.validate(candidate, self.baseline)

    def test_draft_upload_race_never_replaces_assets(self):
        spec = importlib.util.spec_from_file_location("upload", ROOT / "scripts/upload-immutable-release.py")
        upload = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(upload)
        for race, content in [(False, b"same"), (True, b"same"), (True, b"different")]:
            assets = {} if race else {"runtime.zip": content}
            calls = []
            def gh(*args):
                calls.append(args)
                self.assertNotIn("--clobber", args)
                self.assertNotIn("delete-asset", args)
                if args[1] == "view":
                    return json.dumps({"isDraft": True, "assets": [{"name": name} for name in assets]})
                if args[1] == "download":
                    (Path(args[-1]) / "runtime.zip").write_bytes(assets["runtime.zip"])
                    return ""
                if args[1] == "upload":
                    # A competing upload and publication occur after the draft check.
                    assets["runtime.zip"] = content
                    raise subprocess.CalledProcessError(1, "upload")
                self.fail("Unexpected release mutation")
            with tempfile.TemporaryDirectory() as directory, patch.object(upload, "gh", gh):
                asset = Path(directory) / "runtime.zip"
                asset.write_bytes(b"same")
                if content == b"different":
                    with self.assertRaises(ValueError): upload.upload("runtime-tag", [asset])
                else:
                    upload.upload("runtime-tag", [asset])
                self.assertEqual(assets["runtime.zip"], content)
                self.assertEqual(sum(call[1] == "upload" for call in calls), int(race))

    def test_immutable_release_assets_cannot_be_replaced(self):
        # The catalog channel is published from MacGacha/runtime-catalog. No workflow here replaces assets.
        self.assertFalse((ROOT / ".github/workflows/runtime-catalog.yml").exists())
        for path in (ROOT / ".github/workflows").glob("*.yml"):
            commands = [line for line in path.read_text().splitlines() if not line.lstrip().startswith("#")]
            self.assertFalse(any("--clobber" in line for line in commands), path.name)

    def test_release_write_access_is_isolated_from_build(self):
        workflow = ROOT / ".github/workflows/release.yml"
        jobs = json.loads(subprocess.check_output([
            "ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.load_file(ARGV[0]).fetch('jobs'))",
            str(workflow),
        ]))
        build = jobs["build"]
        self.assertEqual(build["permissions"]["contents"], "read")
        self.assertNotIn("GH_TOKEN", build.get("env", {}))
        for step in build["steps"]:
            if "GH_TOKEN" in step.get("env", {}):
                self.assertIn("gh ", step["run"])
                self.assertNotIn("package-dmg.sh", step["run"])
                self.assertNotIn("SPARKLE_ED_PRIVATE_KEY", step["env"])
        draft = jobs["draft"]
        self.assertEqual(draft["needs"], "build")
        self.assertEqual(draft["permissions"]["contents"], "write")
        self.assertNotIn("GH_TOKEN", draft.get("env", {}))
        self.assertEqual([step for step in draft["steps"] if "GH_TOKEN" in step.get("env", {})], [draft["steps"][-1]])
        self.assertIn("gh release create", draft["steps"][-1]["run"])
        self.assertIn("--draft", draft["steps"][-1]["run"])
        self.assertNotIn("actions/checkout", json.dumps(draft))
        self.assertIn("needs.build.outputs.artifact", json.dumps(draft))
        self.assertIn("needs.build.outputs.checksum", json.dumps(draft))

    def test_workflow_actions_are_immutable(self):
        for path in (ROOT / ".github/workflows").glob("*.yml"):
            for action in re.findall(r"uses:\s*(\S+)", path.read_text()):
                self.assertRegex(action, r"^[\w.-]+/[\w./-]+@[0-9a-f]{40}$", str(path))

    def test_catalog_key_configuration_rejects_placeholders_and_supports_rotation(self):
        import base64
        key_spec = importlib.util.spec_from_file_location("catalog_keys", ROOT / "scripts/check-runtime-catalog-keys.py")
        keys = importlib.util.module_from_spec(key_spec); key_spec.loader.exec_module(keys)
        first = base64.b64encode(bytes(range(32))).decode()
        second = base64.b64encode(bytes(range(1, 33))).decode()
        self.assertEqual(len(keys.validate(first + "," + second)), 2)
        for value in ["", "UNCONFIGURED", first + "," + first, base64.b64encode(bytes(32)).decode()]:
            with self.assertRaises(Exception): keys.validate(value)
    def setUp(self):
        self.catalog = json.loads((ROOT / "RuntimeCatalog/runtime-catalog.json").read_text())
        self.baseline = json.loads((ROOT / "App/Resources/runtime-manifest.json").read_text())

    def test_initial_catalog_and_strict_revision(self):
        module.validate(self.catalog, self.baseline)
        with self.assertRaises(ValueError):
            module.validate(self.catalog, self.baseline, self.catalog)
        next_catalog = copy.deepcopy(self.catalog)
        next_catalog["revision"] += 1
        module.validate(next_catalog, self.baseline, self.catalog)

    def test_wine1122_upgrade_preserves_published_history_and_rejects_foreign_abi_helpers(self):
        previous = json.loads((ROOT / 'Packages/LauncherKit/Tests/RuntimeManagerTests/Fixtures/catalog-r3.json').read_text())
        module.validate(self.catalog, self.baseline, previous)
        for kind in ['crypt32Fix', 'surroundAudio']:
            candidate = copy.deepcopy(self.catalog)
            identity = previous['recommendedHelpers'][kind]
            binding = next(b for b in candidate['helperBindings'] if b['componentID'] == identity)
            binding['profileIDs'].append('d3dmetal-wine11.22mg1.0-gptk4.0b3')
            with self.assertRaisesRegex(ValueError, 'ABI-specific'):
                module.validate(candidate, self.baseline)

    def test_rejects_identity_reuse_and_unknown_profile(self):
        baseline_ids = {component["id"] for component in self.baseline["components"]}
        def reuse_identity(c):
            next(x for x in c["manifest"]["components"] if x["id"] in baseline_ids).update(size=1)
        for mutate in [reuse_identity,
                       lambda c: c["bundleBindings"][0].update(profileID="unknown"),
                       lambda c: c.update(clientContract="unknown")]:
            candidate = copy.deepcopy(self.catalog)
            mutate(candidate)
            with self.assertRaises(ValueError): module.validate(candidate, self.baseline)

    def test_requires_https_and_pinned_archives(self):
        for mutate in [lambda c: c.update(url="http://example.com/archive"),
                       lambda c: c.update(sha256={"algorithm": "md5", "hex": "0" * 32})]:
            candidate = copy.deepcopy(self.catalog)
            component = candidate["manifest"]["components"][0]
            component["version"] += "-new"
            component["id"] += "-new"
            mutate(component)
            with self.assertRaises(ValueError): module.validate(candidate, self.baseline)

    def test_split_d3dmetal_patch_must_keep_https_and_compiled_helper(self):
        source = next(c for c in self.catalog["manifest"]["components"] if c["sourceMode"] == "patchedDownload")
        for field, value in [
            ("url", "http://example.com/patch.tar.gz"),
            ("helperSha256", {"algorithm": "sha256", "hex": "b" * 64}),
        ]:
            candidate = copy.deepcopy(self.catalog)
            component = next(c for c in candidate["manifest"]["components"] if c["id"] == source["id"])
            component["patch"][field] = value
            with self.assertRaises(ValueError): module.validate(candidate, self.baseline)

    def test_history_cannot_be_dropped_or_binding_changed(self):
        for mutate in [lambda c: c["manifest"]["components"].pop(),
                       lambda c: c["helperBindings"][0].update(profileIDs=[])]:
            candidate = copy.deepcopy(self.catalog)
            candidate["revision"] += 1
            mutate(candidate)
            with self.assertRaises(ValueError): module.validate(candidate, self.baseline, self.catalog)

    def test_client_layout_and_complete_recommendations(self):
        for key in ["recommendedBundles", "recommendedHelpers"]:
            candidate = copy.deepcopy(self.catalog)
            candidate[key] = {}
            with self.assertRaises(ValueError): module.validate(candidate, self.baseline)
        candidate = copy.deepcopy(self.catalog)
        component = copy.deepcopy(next(c for c in candidate["manifest"]["components"] if c["kind"] == "genshinFps"))
        original = component["id"]
        component.update(id=original + "-new", version=component["version"] + "-new", wineBinary="arbitrary.exe")
        candidate["manifest"]["components"].append(component)
        binding = copy.deepcopy(next(b for b in candidate["helperBindings"] if b["componentID"] == original))
        binding["componentID"] = component["id"]
        candidate["helperBindings"].append(binding)
        candidate["recommendedHelpers"]["genshinFps"] = component["id"]
        with self.assertRaises(ValueError): module.validate(candidate, self.baseline)

    def test_retry_uses_highest_immutable_snapshot_and_identical_bytes(self):
        newer = copy.deepcopy(self.catalog)
        newer["revision"] += 1
        previous = module.latest_previous([self.catalog, newer])
        self.assertEqual(previous, newer)
        with self.assertRaises(ValueError): module.validate(self.catalog, self.baseline, previous, resume_identical=True)
        module.validate(newer, self.baseline, previous, resume_identical=True)
        changed = copy.deepcopy(newer)
        changed["recommendedHelpers"]["surroundAudio"] = "surround-audio-wine-11.20-1"
        with self.assertRaises(ValueError): module.validate(changed, self.baseline, previous, resume_identical=True)
        with self.assertRaises(ValueError): module.latest_previous([changed, newer])
        self.assertIsNone(module.latest_previous([]))

    def test_missing_channel_and_incomplete_snapshot_are_recoverable(self):
        entries = [
            {"tag_name": "runtime-catalog-v1", "draft": False, "assets": []},
            {"tag_name": "runtime-catalog-v1-r1", "draft": False, "assets": [{"name": "runtime-catalog.json"}]},
            {"tag_name": "runtime-catalog-v1-r2", "draft": False, "assets": []},
            {"tag_name": "runtime-catalog-v1-r99", "draft": True, "assets": []},
        ]
        self.assertEqual(module.publication_state(entries), {
            "channelHasAsset": False, "latestCompleteSnapshot": "runtime-catalog-v1-r1", "highestRevision": 2})
        entries[2]["assets"] = [{"name": "runtime-catalog.json"}]
        self.assertEqual(module.publication_state(entries)["latestCompleteSnapshot"], "runtime-catalog-v1-r2")

    def test_apple_assets_use_release_metadata_without_downloading(self):
        candidate = copy.deepcopy(self.catalog)
        component = copy.deepcopy(next(c for c in candidate["manifest"]["components"] if c.get("consent") == "appleGPTK"))
        component.update(id=component["id"] + "-new", version=component["version"] + "-new")
        candidate["manifest"]["components"].append(component)
        asset = {"name": component["url"].rsplit("/", 1)[1], "browser_download_url": component["url"],
                 "size": component["size"], "state": "uploaded", "digest": "sha256:" + component["sha256"]["hex"]}
        class Result:
            stdout = json.dumps({"assets": [asset]})
        with patch.object(module.urllib.request, "build_opener") as opener:
            with patch.object(module.subprocess, "run", return_value=Result()):
                module.verify_assets(candidate, self.catalog["manifest"], None)
            opener.return_value.open.assert_not_called()
        asset["digest"] = "sha256:" + "0" * 64
        Result.stdout = json.dumps({"assets": [asset]})
        with patch.object(module.subprocess, "run", return_value=Result()):
            with self.assertRaises(ValueError): module.verify_assets(candidate, self.catalog["manifest"], None)

    def test_new_asset_requires_matching_bytes_and_size(self):
        candidate = copy.deepcopy(self.catalog)
        component = copy.deepcopy(candidate["manifest"]["components"][0])
        component.update(id=component["id"] + "-new", version=component["version"] + "-new",
                         size=3, sha256={"algorithm": "sha256", "hex": hashlib.sha256(b"abc").hexdigest()})
        candidate["manifest"]["components"].append(component)

        class Response(io.BytesIO):
            status = 200

        class Opener:
            def __init__(self, payload): self.payload = payload
            def open(self, request, timeout): return Response(self.payload)

        for payload in [b"ab", b"abcd", b"bad"]:
            with patch.object(module.urllib.request, "build_opener", return_value=Opener(payload)):
                with self.assertRaises(ValueError):
                    module.verify_assets(candidate, self.catalog["manifest"], None)
        with patch.object(module.urllib.request, "build_opener", return_value=Opener(b"abc")):
            module.verify_assets(candidate, self.catalog["manifest"], None)

    def test_patch_helper_digest_must_match_the_archive(self):
        def packed(*names):
            buffer = io.BytesIO()
            with tarfile.open(fileobj=buffer, mode="w:gz") as archive:
                for name in names:
                    info = tarfile.TarInfo(name); info.size = 6
                    archive.addfile(info, io.BytesIO(b"helper"))
            return buffer.getvalue()
        data = packed("prepare-d3dmetal-runtime", "libD3DMetalSidecar.dylib")
        digest = lambda value: {"algorithm": "sha256", "hex": hashlib.sha256(value).hexdigest()}
        class Response(io.BytesIO):
            status = 200
        class Opener:
            def open(self, request, timeout): return Response(data)
        entry = {"url": "https://fixtures.invalid/patch.tar.gz", "size": len(data), "archive": "tar.gz", "sha256": digest(data), "helperSha256": digest(b"helper")}
        module.verify_patch_helper(entry, Opener())
        for change in [{"helperSha256": digest(b"earlier")}, {"sha256": digest(b"x")}, {"size": len(data) - 1}]:
            with self.assertRaises(ValueError): module.verify_patch_helper({**entry, **change}, Opener())
        data = packed("prepare-d3dmetal-runtime")
        with self.assertRaisesRegex(ValueError, "incomplete"):
            module.verify_patch_helper({**entry, "size": len(data), "sha256": digest(data)}, Opener())

    def test_identities_cannot_differ_only_by_case(self):
        catalog = copy.deepcopy(self.catalog)
        component = copy.deepcopy(next(c for c in catalog["manifest"]["components"] if c["id"] == "wine-11.22-macgacha-1.4"))
        component["version"] = component["version"].upper(); component["id"] = "wine-" + component["version"]
        catalog["manifest"]["components"].append(component)
        with self.assertRaisesRegex(ValueError, "only by case"): module.validate(catalog, self.baseline)

    def tolerant(self):
        catalog = copy.deepcopy(self.catalog)
        catalog["clientContract"], catalog["revision"] = module.TOLERANT, self.catalog["revision"] + 1
        return catalog

    def test_tolerant_contract_ranks_recommendations_and_accepts_new_helpers(self):
        baseline = json.loads((ROOT / "App/Resources/runtime-manifest.json").read_text())
        catalog = self.tolerant()
        newest = catalog["recommendedBundles"]["dxmt"]
        older = next(b["id"] for b in catalog["manifest"]["bundles"] if b["backend"] == "dxmt" and b["id"] != newest)
        catalog["recommendedBundles"]["dxmt"] = [newest, older]
        old = next(c for c in catalog["manifest"]["components"] if c.get("patch"))
        component = copy.deepcopy(old)
        component["version"] += ".next"; component["id"] += ".next"; component["requires"] = ["patch-arguments-2"]
        component["patch"]["helperSha256"]["hex"] = "b" * 64
        catalog["manifest"]["components"].append(component)
        module.validate(catalog, baseline, self.catalog)
        strict = copy.deepcopy(catalog); strict["clientContract"] = module.STRICT
        with self.assertRaises(ValueError): module.validate(strict, baseline, self.catalog)
        with self.assertRaises(ValueError): module.validate({**strict, "revision": 99}, baseline, catalog)
        for value in [[], [newest, newest], [newest, "dxmt-unknown"], [1]]:
            broken = copy.deepcopy(catalog); broken["recommendedBundles"]["dxmt"] = value
            with self.assertRaises(ValueError): module.validate(broken, baseline, self.catalog)
        for value in [[], ["Bad Name"], "text", ["a", "a"]]:
            broken = copy.deepcopy(catalog); broken["manifest"]["components"][-1]["requires"] = value
            with self.assertRaises(ValueError): module.validate(broken, baseline, self.catalog)

if __name__ == "__main__": unittest.main()
