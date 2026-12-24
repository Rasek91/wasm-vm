#!/usr/bin/env python3
"""test/pi/update-test.py: deploy/pi/wasm-vm-wisp-update against a registry in memory.

Which images it installs: only what .github/workflows/wisp.yml built for main or a version tag, which
the real GitHub CLI checks (the version the updater pins; it is downloaded, or GH_ARCHIVE names the
.tar.gz). The attestations are signed here with openssl, by a certificate authority and a time
stamping authority of the test's own, like Sigstore's. And as whom it runs what it downloaded, which
needs root and systemd: without them (CI has both) those tests are left out.
  sudo test/pi/update-test.py
"""

import base64
import gzip
import hashlib
import importlib.machinery
import importlib.util
import io
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
import urllib.error
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.environ.get("UPDATER") or os.path.join(HERE, "../../deploy/pi/wasm-vm-wisp-update")
UNIT = os.path.join(os.path.dirname(SCRIPT), "systemd/wasm-vm-wisp-update.service")
SYSTEMD = os.geteuid() == 0 and os.path.isdir("/run/systemd/system")
REPO = "Rasek91/wasm-vm"
REF = "ghcr.io/rasek91/wasm-vm/wisp:main"
INDEX = "application/vnd.oci.image.index.v1+json"
MANIFEST = "application/vnd.oci.image.manifest.v1+json"
BUNDLE = "application/vnd.dev.sigstore.bundle.v0.3+json"
REFUSED = r"isn't verified as built by rasek91/wasm-vm's wisp.yml .*: not installed. gh says: .+ \(exit 1\)$"
ARCH = {"aarch64": "arm64", "x86_64": "amd64"}[platform.machine()]


def digest(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def openssl(*args, stdin=None):
    return subprocess.run(["openssl", *args], input=stdin, check=True, capture_output=True).stdout


def b64(data):
    return base64.b64encode(data).decode()


class Sigstore:
    """A certificate authority like Fulcio and a time stamping authority."""

    def __init__(self, path):
        self.path = path
        os.mkdir(path)
        for ca in "ca", "tsa-ca":
            self._key(ca)
            openssl("req", "-x509", "-new", "-key", self.file(ca + ".key"), "-days", "2", "-out", self.file(ca + ".pem"),
                    "-subj", f"/O=wasm-vm test/CN={ca}", "-addext", "keyUsage=critical,keyCertSign")
        self._key("tsa")
        self._certificate("tsa", "tsa-ca", "keyUsage=critical,digitalSignature\nextendedKeyUsage=critical,timeStamping\n"
                                           "subjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n")
        self.write("serial", b"01\n")
        self.write("tsa.cnf", b"[tsa]\ndefault_policy=1.2.3.4\ndigests=sha256\naccuracy=secs:1\nsigner_digest=sha256\n"
                              b"serial=" + self.file("serial").encode() + b"\n")
        chain = lambda *names: {"certificates": [{"rawBytes": b64(self._der(n))} for n in names]}
        self.write("trusted_root.jsonl", json.dumps({
            "mediaType": "application/vnd.dev.sigstore.trustedroot+json;version=0.1",
            "certificateAuthorities": [{"subject": {"organization": "wasm-vm test", "commonName": "ca"}, "uri": "https://ca.invalid",
                                        "certChain": chain("ca"), "validFor": {"start": "2020-01-01T00:00:00Z"}}],
            "timestampAuthorities": [{"subject": {"organization": "wasm-vm test", "commonName": "tsa"}, "uri": "https://tsa.invalid",
                                      "certChain": chain("tsa", "tsa-ca"), "validFor": {"start": "2020-01-01T00:00:00Z"}}],
        }).encode() + b"\n")

    def file(self, name):
        return os.path.join(self.path, name)

    def write(self, name, data):
        with open(self.file(name), "wb") as f:
            f.write(data)

    def _key(self, name):
        openssl("genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-out", self.file(name + ".key"))

    def _certificate(self, name, ca, extensions):
        self.write(name + ".ext", extensions.encode())
        request = openssl("req", "-new", "-key", self.file(name + ".key"), "-subj", f"/CN={name}")
        openssl("x509", "-req", "-CA", self.file(ca + ".pem"), "-CAkey", self.file(ca + ".key"), "-days", "1",
                "-extfile", self.file(name + ".ext"), "-out", self.file(name + ".pem"), stdin=request)

    def _der(self, name):
        return openssl("x509", "-in", self.file(name + ".pem"), "-outform", "DER")

    def attest(self, subject, repo=REPO, workflow="wisp.yml", ref="refs/heads/main", runner="github-hosted"):
        """The bundle actions/attest makes for `subject`, in a run of the workflow for `ref`."""
        url = f"https://github.com/{repo}"
        identity = f"{url}/.github/workflows/{workflow}@{ref}"
        claims = {8: "https://token.actions.githubusercontent.com", 9: identity, 10: "c" * 40, 11: runner, 12: url,
                  13: "c" * 40, 14: ref, 16: f"https://github.com/{repo.split('/')[0]}", 18: identity, 19: "c" * 40}
        self._key("leaf")
        self._certificate("leaf", "ca", "keyUsage=critical,digitalSignature\nextendedKeyUsage=codeSigning\n"
                          f"subjectAltName=critical,URI:{identity}\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n"
                          + "".join(f"1.3.6.1.4.1.57264.1.{n}=ASN1:UTF8String:{v}\n" for n, v in claims.items()))
        statement = json.dumps({
            "_type": "https://in-toto.io/Statement/v1", "predicateType": "https://slsa.dev/provenance/v1", "predicate": {},
            "subject": [{"name": "ghcr.io/x/y/wisp", "digest": {"sha256": subject.removeprefix("sha256:")}}],
        }).encode()
        kind = "application/vnd.in-toto+json"
        signature = openssl("dgst", "-sha256", "-sign", self.file("leaf.key"),
                            stdin=f"DSSEv1 {len(kind)} {kind} {len(statement)} ".encode() + statement)
        self.write("signature", signature)
        self.write("query", openssl("ts", "-query", "-data", self.file("signature"), "-sha256", "-cert"))
        stamp = openssl("ts", "-reply", "-config", self.file("tsa.cnf"), "-section", "tsa", "-queryfile", self.file("query"),
                        "-signer", self.file("tsa.pem"), "-inkey", self.file("tsa.key"))
        return {"mediaType": BUNDLE,
                "verificationMaterial": {"certificate": {"rawBytes": b64(self._der("leaf"))},
                                         "timestampVerificationData": {"rfc3161Timestamps": [{"signedTimestamp": b64(stamp)}]}},
                "dsseEnvelope": {"payload": b64(statement), "payloadType": kind, "signatures": [{"sig": b64(signature)}]}}


class Registry:
    """ghcr.io's answers, in the place of the updater's urllib opener."""

    def __init__(self, internet):
        self.internet, self.paths, self.asked = internet, {}, []

    def put(self, kind, name, data, media="application/octet-stream"):
        self.paths[f"https://ghcr.io/v2/rasek91/wasm-vm/wisp/{kind}/{name}"] = (data, media)
        return {"mediaType": media, "digest": digest(data), "size": len(data)}

    def manifest(self, document, tag=None):
        data = json.dumps(document).encode()
        for name in filter(None, (digest(data), tag)):
            d = self.put("manifests", name, data, document["mediaType"])
        return d

    def blob(self, data, media):
        return self.put("blobs", digest(data), data, media)

    def image(self, script, tag):
        """An image like build/Dockerfile.wisp's with `script` as its /wasm-vm: its index's digest."""
        layer = io.BytesIO()
        with tarfile.open(fileobj=layer, mode="w") as tar:
            info = tarfile.TarInfo("wasm-vm")
            info.size, info.mode = len(script), 0o755
            tar.addfile(info, io.BytesIO(script))
        config = self.blob(b"{}", "application/vnd.oci.image.config.v1+json")
        platform_manifest = self.manifest({"schemaVersion": 2, "mediaType": MANIFEST, "config": config, "layers": [
            self.blob(gzip.compress(layer.getvalue()), "application/vnd.oci.image.layer.v1.tar+gzip")]})
        return self.manifest({"schemaVersion": 2, "mediaType": INDEX, "manifests": [
            dict(platform_manifest, platform={"os": "linux", "architecture": ARCH})]}, tag)["digest"]

    def attach(self, subject, *bundles):
        """`bundles` as referrers of `subject`, under the tag ghcr.io has them."""
        attached = [dict(self.manifest({"schemaVersion": 2, "mediaType": MANIFEST, "layers": [
            self.blob(json.dumps(b, indent=2).encode(), BUNDLE)]}), artifactType=BUNDLE) for b in bundles]
        self.manifest({"schemaVersion": 2, "mediaType": INDEX, "manifests": attached}, subject.replace(":", "-"))

    def open(self, request, timeout):
        url = request.full_url
        self.asked.append(url)
        if url.startswith("https://github.com/cli/cli/"):
            if "GH_ARCHIVE" in os.environ:
                return open(os.environ["GH_ARCHIVE"], "rb")
            return self.internet.open(request, timeout=timeout)
        if url not in self.paths:
            raise urllib.error.HTTPError(url, 404, "Not Found", {}, None)
        data, media = self.paths[url]
        answer = io.BytesIO(data)
        answer.headers = {"Docker-Content-Digest": digest(data), "Content-Type": media}
        return answer


# A server's binary that tells who it is and what it can do.
PROBE = b"""#!/bin/sh
echo "usage: wasm-vm wisp"
echo "uid=$(id -u)"
grep Cap /proc/self/status
for f in %(lib)s/planted /etc/planted /usr/planted; do (echo > $f) 2> /dev/null && echo "wrote $f"; done
cat %(etc)s/token 2> /dev/null
grep -v lo: /proc/net/dev | tail -n +3
echo %(name)s
"""


class Update(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # (Not in /tmp: a unit with PrivateTmp has another one.)
        cls.top = tempfile.mkdtemp(prefix="wasm-vm-update-test.", dir="/var/lib" if os.geteuid() == 0 else None)
        cls.addClassCleanup(shutil.rmtree, cls.top)
        os.chmod(cls.top, 0o755)
        cls.sigstore = Sigstore(os.path.join(cls.top, "sigstore"))
        cls.other_sigstore = Sigstore(os.path.join(cls.top, "other-sigstore"))
        cls.gh = None

    def setUp(self):
        self.dir = tempfile.mkdtemp(dir=self.top)
        os.chmod(self.dir, 0o755)
        loader = importlib.machinery.SourceFileLoader("updater", SCRIPT)
        self.updater = u = importlib.util.module_from_spec(importlib.util.spec_from_loader("updater", loader))
        loader.exec_module(u)
        self.lib, self.etc = os.path.join(self.dir, "lib"), os.path.join(self.dir, "etc")
        u.CONF, u.LIB, u.STATE = os.path.join(self.etc, "wisp.env"), self.lib, os.path.join(self.dir, "state/installed.json")
        if not SYSTEMD:
            u.RUN = os.path.join(self.dir, "run")
        u.GH_OPTIONS = ("--custom-trusted-root", self.sigstore.file("trusted_root.jsonl"))
        os.makedirs(self.lib)
        os.makedirs(self.etc)
        with open(u.CONF, "w") as f:
            f.write(f"WISP_IMAGE={REF}\n")
        with open(os.path.join(self.etc, "token"), "w", opener=lambda p, fl: os.open(p, fl, 0o600)) as f:
            f.write("the token\n")
        if self.gh:
            shutil.copy(self.gh, self.lib)
        u.opener = self.registry = Registry(u.opener)
        self.ran = []
        unprivileged = u.unprivileged if SYSTEMD else self.without_systemd

        def spy(command, *args, **kwargs):
            r = unprivileged(command, *args, **kwargs)
            self.ran.append((command, r))
            return r
        u.unprivileged = spy

    def without_systemd(self, command, seconds, *properties, env=()):
        """The same decisions without systemd's sandbox: as nobody if this is root."""
        drop = ["setpriv", "--reuid=65534", "--regid=65534", "--clear-groups"] if os.geteuid() == 0 else []
        return subprocess.run(drop + command, capture_output=True, timeout=seconds, env=dict(e.split("=", 1) for e in env) | {"PATH": os.defpath})

    def update(self, *args):
        """Runs the updater: what it said, and why it failed or None."""
        out, failure = io.StringIO(), None
        with mock.patch.object(sys, "argv", ["wasm-vm-wisp-update", "--no-restart", *args]), mock.patch("sys.stdout", out), \
                mock.patch.object(self.updater.os, "geteuid", lambda: 0):
            try:
                self.updater.main()
            except self.updater.Failed as e:
                failure = str(e)
        gh = os.path.join(self.lib, f"gh-{self.updater.GH_VERSION}")
        if os.path.exists(gh) and not Update.gh:
            Update.gh = shutil.copy(gh, self.top)
        return out.getvalue(), failure

    def probe(self, name):
        return PROBE % {b"lib": self.lib.encode(), b"etc": self.etc.encode(), b"name": name.encode()}

    def installed(self):
        try:
            with open(os.path.join(self.lib, "wasm-vm"), "rb") as f:
                return f.read().split()[-1].decode()
        except FileNotFoundError:
            return None

    def binaries_run(self):
        return [c for c, _ in self.ran if c[0].startswith(os.path.join(self.lib, "wasm-vm"))]

    def attested(self, name, tag="main", **run):
        image = self.registry.image(self.probe(name), tag)
        self.registry.attach(image, self.sigstore.attest(image, **run))
        return image

    def test_installs_what_the_workflow_built(self):
        image = self.attested("new")
        said, failure = self.update()
        self.assertIsNone(failure)
        self.assertEqual(self.installed(), "new")
        self.assertIn(f"{image}: built by https://github.com/{REPO}/.github/workflows/wisp.yml@refs/heads/main, commit cccc", said)
        self.assertEqual(self.updater.load_state()["index_digest"], image)
        self.assertGreater(self.updater.load_state()["signed_at"], 1.7e9)
        # Again: nothing to do, and nothing runs.
        self.ran.clear()
        said, failure = self.update()
        self.assertIsNone(failure)
        self.assertIn("up to date", said)
        self.assertEqual(self.ran, [])

    def test_a_version_tags_image(self):
        self.attested("release", tag="1.2.3", ref="refs/tags/v1.2.3")
        self.assertIsNone(self.update("--image", REF.replace("main", "1.2.3"), "--save")[1])
        self.assertEqual(self.installed(), "release")
        self.assertEqual(self.updater.read_conf()["WISP_IMAGE"], REF.replace("main", "1.2.3"))

    def test_no_attestation(self):
        self.attested("old")
        self.assertIsNone(self.update()[1])
        self.ran.clear()
        self.registry.image(self.probe("evil"), "main")
        for args in (), ("--force",), ("--check",), ("--image", REF):
            self.assertIn("has no attestation", self.update(*args)[1])
        self.assertEqual(self.installed(), "old")
        self.assertEqual(self.ran, [])

    def test_wrong_attestations(self):
        wrong = {
            "a pull request": dict(ref="refs/pull/12/merge"),
            "another branch": dict(ref="refs/heads/main2"),
            "a branch named like the end of the identity": dict(ref="refs/heads/x@refs/heads/main"),
            "a tag that isn't a version": dict(ref="refs/tags/vx"),
            "another workflow": dict(workflow="ci.yml"),
            "a workflow with a longer name": dict(workflow="wisp.yml.yml"),
            "another repository": dict(repo="someone/wasm-vm"),
            "a repository with a longer name": dict(repo=REPO + "2"),
            "a runner of somebody's own": dict(runner="self-hosted"),
        }
        image = self.registry.image(self.probe("evil"), "main")
        bundles = {why: self.sigstore.attest(image, **run) for why, run in wrong.items()}
        bundles["another image's"] = self.sigstore.attest(digest(b"another image"))
        bundles["not Sigstore's"] = self.other_sigstore.attest(image)
        bundles["changed after it was signed"] = changed = self.sigstore.attest(digest(b"x"))
        statement = base64.b64decode(changed["dsseEnvelope"]["payload"])
        changed["dsseEnvelope"]["payload"] = b64(statement.replace(digest(b"x")[7:].encode(), image[7:].encode()))
        for why, bundle in [*bundles.items(), ("all of them", None)]:
            with self.subTest(why):
                self.registry.attach(image, *([bundle] if bundle else bundles.values()))
                # (gh's own answer: exit 1. Not that it couldn't run.)
                self.assertRegex(self.update()[1] or "it was installed", REFUSED)
                self.assertIsNone(self.installed())
                self.assertEqual(self.binaries_run(), [])
        # The right one next to them is enough.
        self.registry.attach(image, *bundles.values(), self.sigstore.attest(image))
        self.assertIsNone(self.update()[1])
        self.assertEqual(self.installed(), "evil")

    def test_attestations_that_are_not_any(self):
        image = self.registry.image(self.probe("evil"), "main")
        for junk in {}, [], {"mediaType": BUNDLE}, "x":
            self.registry.attach(image, junk)
            self.assertRegex(self.update()[1], REFUSED)
        self.registry.put("manifests", image.replace(":", "-"), b"[]", INDEX)
        self.assertIn("can't be read", self.update()[1])
        self.assertEqual(self.binaries_run(), [])

    def test_a_tag_that_goes_back(self):
        old = self.attested("old")
        index = self.registry.paths[f"https://ghcr.io/v2/rasek91/wasm-vm/wisp/manifests/{old}"]
        self.assertIsNone(self.update()[1])
        state = self.updater.load_state()
        self.attested("new")
        self.assertIsNone(self.update()[1])
        # (Attested in the same second as the old one, or the next.)
        self.updater.write_state(dict(self.updater.load_state(), signed_at=state["signed_at"] + 60))
        self.registry.put("manifests", "main", *index)
        self.assertIn("older than the installed one", self.update()[1])
        self.assertEqual(self.installed(), "new")
        self.assertIsNone(self.update("--force")[1])
        self.assertEqual(self.installed(), "old")

    def test_check_installs_nothing(self):
        self.attested("new")
        said, failure = self.update("--check")
        self.assertIsNone(failure)
        self.assertIn("built by https://github.com/", said)
        self.assertIn("an update is available", said)
        self.assertIsNone(self.installed())
        self.assertEqual(self.binaries_run(), [])

    def test_images_nobody_vouches_for(self):
        with mock.patch.object(self.updater, "resolve", lambda ref, arch: (None, "sha256:" + "0" * 64, b"", None, None)):
            for ref in "registry.invalid/rasek91/wasm-vm/wisp:main", "ghcr.io/rasek91/wisp:main", "ghcr.io/rasek91/wasm-vm/other:main":
                self.assertIn("says which repository must have built it", self.update("--image", ref)[1])

    def test_another_gh_than_the_pinned_one(self):
        self.attested("new")
        gh = os.path.join(self.lib, f"gh-{self.updater.GH_VERSION}")
        if os.path.exists(gh):
            os.remove(gh)
        self.updater.GH_SHA256 = {ARCH: "0" * 64}
        self.assertIn(f"expected sha256:{'0' * 64}", self.update()[1])
        self.assertEqual(self.ran, [])
        self.assertIsNone(self.installed())

    def check_rights(self):
        [(_, r)] = [x for x in self.ran if x[0][0].startswith(os.path.join(self.lib, "wasm-vm"))]
        said = r.stdout.decode()
        uid = int(re.search(r"^uid=(\d+)$", said, re.M).group(1))
        self.assertGreaterEqual(uid, 61184, said)  # systemd's dynamic users
        self.assertLessEqual(uid, 65519, said)
        self.assertEqual(set(re.findall(r"^Cap\w+:\s*(\w+)$", said, re.M)), {"0" * 16})
        self.assertNotIn("wrote", said)
        self.assertNotIn("the token", said)
        # No interface but lo: after the capabilities comes the name.
        self.assertRegex(said, r"CapAmb:\s*0+\n\w+\n$")

    @unittest.skipUnless(SYSTEMD, "needs root and systemd")
    def test_the_new_binary_has_no_rights(self):
        self.attested("new")
        self.assertIsNone(self.update()[1])
        self.check_rights()
        own = os.path.join(self.dir, "own")
        with open(own, "wb") as f:
            f.write(self.probe("own"))
        self.ran.clear()
        self.assertIsNone(self.update("--binary", own)[1])
        self.assertEqual(self.installed(), "own")
        self.check_rights()

    @unittest.skipUnless(SYSTEMD, "needs root and systemd")
    def test_a_binary_that_does_not_run(self):
        for script, why in (b"#!/bin/sh\necho no\nexit 3\n", "no usage text (exit 3)"), (b"\x7fELF", "doesn't run here"):
            image = self.registry.image(script, "main")
            self.registry.attach(image, self.sigstore.attest(image))
            self.assertIn(why, self.update()[1])
            self.assertIsNone(self.installed())

    @unittest.skipUnless(SYSTEMD and "IN_UNIT" not in os.environ, "needs root and systemd")
    def test_in_the_timers_unit(self):
        """An update with the settings of wasm-vm-wisp-update.service."""
        with open(UNIT) as f:
            settings = [line for line in f.read().split("[Service]")[1].splitlines()
                        if re.match(r"[A-Z]\w+=", line) and not re.match("Type=|ExecStart=|ReadWritePaths=", line)]
        self.assertIn("ProtectSystem=strict", settings)
        # (The unit sees no /home, where the checkout may be.)
        shutil.copytree(os.path.dirname(SCRIPT), os.path.join(self.dir, "pi"))
        test = shutil.copy(__file__, self.dir)
        env = {"IN_UNIT": "1", "UPDATER": os.path.join(self.dir, "pi/wasm-vm-wisp-update")}
        if "GH_ARCHIVE" in os.environ:
            env["GH_ARCHIVE"] = shutil.copy(os.environ["GH_ARCHIVE"], self.dir)
        # (The test's directories are in /var/lib, the installed ones in the unit's ReadWritePaths.)
        r = subprocess.run(["systemd-run", "--quiet", "--pipe", "--wait", "--collect",
                            *(f"--property={s}" for s in [*settings, "ReadWritePaths=/var/lib"]),
                            *(f"--setenv={k}={v}" for k, v in env.items()), sys.executable, "-B", test,
                            "Update.test_the_new_binary_has_no_rights"], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("Ran 1 test", r.stderr)
        self.assertNotIn("skipped", r.stderr)


if __name__ == "__main__":
    sys.dont_write_bytecode = True
    if os.environ.get("CI") and not SYSTEMD:
        sys.exit("run it as root on a machine with systemd")
    unittest.main()
