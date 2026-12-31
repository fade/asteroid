#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Exercise the actual XML credential filter without starting a container."""
import os
from pathlib import Path
import subprocess
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]


class IcecastConfig(unittest.TestCase):
    def render(self, template="icecast-base.xml", **settings):
        env = {key: value for key, value in os.environ.items()
               if key not in ("ICECAST_ADMIN_USER", "ICECAST_ADMIN_PASSWORD")}
        env.update(settings)
        return subprocess.run(
            ["sh", str(ROOT / "docker/configure-icecast.sh"),
             str(ROOT / "docker" / template)],
            env=env, capture_output=True, text=True, check=False)

    def test_missing_and_invalid_credentials_are_refused(self):
        for settings in ({}, {"ICECAST_ADMIN_PASSWORD": ""},
                         {"ICECAST_ADMIN_PASSWORD": "synthetic", "ICECAST_ADMIN_USER": ""},
                         {"ICECAST_ADMIN_PASSWORD": "synthetic", "ICECAST_ADMIN_USER": "a:b"},
                         {"ICECAST_ADMIN_PASSWORD": "synthetic\nline"},
                         {"ICECAST_ADMIN_PASSWORD": "synthetic\tvalue"}):
            result = self.render(**settings)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stdout, "")
            self.assertNotIn("synthetic", result.stderr)

    def test_both_templates_accept_the_environment_password(self):
        for template in ("icecast-base.xml", "icecast.xml"):
            result = self.render(template, ICECAST_ADMIN_PASSWORD="synthetic<&>\"'\\value")
            self.assertEqual(result.returncode, 0)
            self.assertEqual(result.stderr, "")
            auth = ET.fromstring(result.stdout).find("authentication")
            self.assertEqual(auth.findtext("admin-user"), "admin")
            self.assertEqual(auth.findtext("admin-password"), "synthetic<&>\"'\\value")
            self.assertNotIn("__ICECAST_ADMIN_", result.stdout)

    def test_custom_username_is_xml_escaped(self):
        result = self.render(ICECAST_ADMIN_PASSWORD="synthetic",
                             ICECAST_ADMIN_USER="test<&>\"'\\user")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(ET.fromstring(result.stdout).findtext("authentication/admin-user"),
                         "test<&>\"'\\user")

    def test_substituted_values_are_not_interpreted_as_template_markers(self):
        result = self.render(ICECAST_ADMIN_PASSWORD="synthetic",
                             ICECAST_ADMIN_USER="__ICECAST_ADMIN_PASSWORD__")
        self.assertEqual(result.returncode, 0)
        auth = ET.fromstring(result.stdout).find("authentication")
        self.assertEqual(auth.findtext("admin-user"), "__ICECAST_ADMIN_PASSWORD__")
        self.assertEqual(auth.findtext("admin-password"), "synthetic")


if __name__ == "__main__":
    unittest.main()
