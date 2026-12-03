"""The headless holder component: private admin API, image gate, lifecycle."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from sirosid_core.components import (  # noqa: E402
    HEADLESS_HOLDER_COMPONENT, KEEP_DATA_APPS, STORAGE_APPS, build_components, component_names,
    lifecycle_component_names, with_optional_components)


class HeadlessHolderTests(unittest.TestCase):
    def test_no_port_is_public(self):
        # The admin API (8781) has no inbound auth and drives a credential
        # holder: it must never get an [http_service] on the public edge.
        self.assertFalse(any(p["public"] for p in HEADLESS_HOLDER_COMPONENT["ports"]))
        self.assertIn(8781, [p["internal"] for p in HEADLESS_HOLDER_COMPONENT["ports"]])

    def test_image_gate_and_order(self):
        base = build_components("", "")
        self.assertNotIn("headless-holder", [c["name"] for c in with_optional_components(base, {})])
        names = [c["name"] for c in with_optional_components(base, {"headless-holder": "img"})]
        self.assertEqual(names.index("headless-holder"), names.index("wallet-proxy") + 1)

    def test_volume_is_kept_but_never_storage_cleared(self):
        # KEEP_DATA keeps its volume; `storage clear` (Mongo data) must not
        # destroy the holder's WSCD keys.
        self.assertIn("headless-holder", KEEP_DATA_APPS)
        self.assertNotIn("headless-holder", STORAGE_APPS)
        self.assertEqual(HEADLESS_HOLDER_COMPONENT["mount"]["destination"], "/data/holder")
        # The live holder's volume is named holder_data; a rename orphans its keys.
        self.assertEqual(HEADLESS_HOLDER_COMPONENT["mount"]["volume"], "holder_data")

    def test_lifecycle_walks_optional_components(self):
        # fly-down / stop / start must reach the holder's app (and its
        # keep-data handling), not orphan it.
        self.assertNotIn("headless-holder", component_names())
        self.assertIn("headless-holder", lifecycle_component_names())


if __name__ == "__main__":
    unittest.main()
