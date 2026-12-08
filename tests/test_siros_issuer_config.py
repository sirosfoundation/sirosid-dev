import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
from sirosid_core.deploy import _siros_issuer_config  # noqa: E402
from sirosid_core.naming import Naming  # noqa: E402
from sirosid_core.resources import Resources  # noqa: E402


class SirosIssuerConfigTests(unittest.TestCase):
    def test_renders_with_every_placeholder_substituted(self):
        text = _siros_issuer_config(Naming("gdc"), Resources(ROOT))
        self.assertIn("sirosid-gdc-siros-issuer", text)
        for var in ("SIROS_ISSUER_BASE_URL", "SIROS_ISSUER_PDP_ENDPOINT",
                    "SIROS_ISSUER_STATUS_AS_URL", "SIROS_ISSUER_STATUS_INGESTION_URL"):
            self.assertNotIn("${" + var + "}", text)


if __name__ == "__main__":
    unittest.main()
