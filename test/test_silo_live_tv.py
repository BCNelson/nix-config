"""Exercise Live TV provisioning against the redacted Silo API contract."""

import importlib.util
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


class LiveTV(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        script = Path(__file__).resolve().parents[1] / "modules/nixos/silo-provision.py"
        spec = importlib.util.spec_from_file_location("provision", script)
        self.app = importlib.util.module_from_spec(spec)
        with patch.dict(os.environ, SILO_URL="http://localhost", SILO_PROVISION_PASSWORD_FILE=tmp.name + "/unused"):
            spec.loader.exec_module(self.app)
        self.spec = dict(playlist="http://fc:5523/list", guide="http://fc:5523/guide", streamLimit=2)
        self.settings = {"access_mode": "everyone"}
        self.sources = {"guide-sources": [], "sources": []}
        self.writes = []
        self.app.call = self.api

    def api(self, method, path, body=None, token=None, if_match=None, etag=None):
        endpoint = path.removeprefix("/api/v2/admin/tv/").split("/")[0]
        if method == "GET":
            if endpoint == "settings":
                etag.append("version")
                return self.settings
            return {"items": self.sources[endpoint]}
        self.writes.append((endpoint, body))
        if method == "PATCH":
            self.assertEqual(if_match, "version")
        if endpoint == "settings":
            self.settings.update(body)
            return
        self.assertEqual(self.settings["access_mode"], "restricted")
        if method == "POST":
            self.sources[endpoint].append(dict(id="1", etag="version", address_origin="http://fc:5523"))
        row = self.sources[endpoint][0]
        row.update({k: v for k, v in body.items() if k not in ("playlist", "url", "allow_private")})
        return row

    def test_reconcile(self):
        self.app.apply_live_tv("test", self.spec)
        self.assertEqual([k for k, _ in self.writes], ["settings", "guide-sources", "sources"])
        self.assertTrue(self.writes[1][1]["allow_private"])
        self.assertTrue(self.writes[2][1]["playlist"]["allow_private"])
        self.writes.clear()
        self.app.apply_live_tv("test", self.spec)
        self.assertFalse(self.writes)
        self.app.apply_live_tv("test", dict(self.spec, streamLimit=1))
        self.assertEqual(self.writes, [("sources", {"stream_limit": 1})])
        self.writes.clear()
        self.app.apply_live_tv("test", dict(self.spec, streamLimit=1, guide="http://fc:5523/new"))
        self.assertEqual(self.writes, [("guide-sources", {"url": "http://fc:5523/new", "allow_private": True})])

    def test_no_import_if_access_update_fails(self):
        def reject(method, *args, **kwargs):
            if method == "PATCH":
                raise RuntimeError("conflict")
            return self.api(method, *args, **kwargs)

        with patch.object(self.app, "call", side_effect=reject) as api:
            with self.assertRaises(RuntimeError):
                self.app.apply_live_tv("test", self.spec)
            self.assertEqual(api.call_count, 2)
