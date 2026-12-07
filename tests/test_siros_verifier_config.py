import re
import tomllib
import unittest
from pathlib import Path
from urllib.parse import urlsplit

import yaml

ROOT = Path(__file__).resolve().parent.parent


class SirosVerifierConfigTests(unittest.TestCase):
    def ui_config(self, filename):
        text = (ROOT / "fixtures" / "siros-verifier" / filename).read_text()
        # The existing DCQL uses TOML 1.1 multiline inline tables, which
        # Python's TOML 1.0 parser does not accept. Parse the new UI table
        # itself and verify that it occurs exactly once in the UI frontend.
        match = re.search(
            r"(?ms)^type = \"ui\"\nname = \"ui\"\n"
            r"(?:  )?\[frontend\.config\]\n(.*?)"
            r"(?=^  \[\[frontend\.config\.presets\]\]|^\[\[frontend\]\])",
            text,
        )
        self.assertIsNotNone(match)
        return tomllib.loads(match.group(1))

    def test_proxy_fixtures_have_identical_registry_config(self):
        local = self.ui_config("proxy.toml")
        fly = self.ui_config("proxy.fly.toml")
        self.assertEqual(local, fly)
        self.assertEqual(
            set(local),
            {
                "invocations",
                "schemes",
                "registry_url",
                "registry_allowed_hosts",
                "registry_cache_seconds",
            },
        )
        registry_url = urlsplit(local["registry_url"])
        self.assertEqual(registry_url.scheme, "https")
        self.assertIn(registry_url.hostname, local["registry_allowed_hosts"])

    def storage_config(self, filename):
        text = (ROOT / "fixtures" / "siros-verifier" / filename).read_text()
        matches = list(
            re.finditer(
                r"(?ms)^  \[backend\.config\.storage\]\n(.*?)(?=^  \[|\Z)",
                text,
            )
        )
        self.assertEqual(len(matches), 1, "exactly one backend storage table")
        return tomllib.loads(matches[0].group(1))

    def test_proxy_fixtures_explicitly_use_shared_mongo_storage(self):
        local = self.storage_config("proxy.toml")
        fly = self.storage_config("proxy.fly.toml")
        for config in (local, fly):
            self.assertEqual(set(config), {"backend", "uri", "database", "collection"})
            self.assertEqual(config["backend"], "mongodb")
            self.assertEqual(config["database"], "siros_verifier")
            self.assertEqual(config["collection"], "presentation_flows")
        self.assertEqual(local["uri"], "mongodb://mongodb:27017")
        self.assertEqual(fly["uri"], "${SIROS_VERIFIER_MONGODB_URI}")

    def zkp_circuit_config(self, filename):
        text = (ROOT / "fixtures" / "siros-verifier" / filename).read_text()
        match = re.search(
            r"(?ms)^  \[backend\.config\.zkp\.circuits\]\n(.*)\Z",
            text,
        )
        self.assertIsNotNone(match)
        parsed = tomllib.loads(match.group(1))
        return {
            "sources": parsed["sources"],
            "allow": parsed["backend"]["config"]["zkp"]["circuits"]["allow"],
        }

    def test_proxy_fixtures_use_the_pinned_siros_catalog_circuit(self):
        local = self.zkp_circuit_config("proxy.toml")
        fly = self.zkp_circuit_config("proxy.fly.toml")
        self.assertEqual(local, fly)
        self.assertEqual(local["sources"], ["https://api.circuits.siros.org"])
        self.assertEqual(len(local["allow"]), 1)
        circuit = local["allow"][0]
        self.assertEqual(circuit["artifact_id"], "nymauth-longfellow-mdoc-v1")
        self.assertNotIn("artifact_path", circuit)
        self.assertEqual(circuit["artifact_bytes"], 1062842)
        self.assertEqual(
            circuit["artifact_sha256"],
            "92dd42fdf99673249eec33c7d07850bd9da66fbdab01ef26391e04c8341c1b7f",
        )

    def test_gdc_san_and_hash_verifier_trust_are_pinned(self):
        config = yaml.safe_load((ROOT / "environments" / "gdc.yaml").read_text())
        self.assertIn(
            "https://sirosid-gdc-siros-verifier.fly.dev",
            config["trusted_verifiers"],
        )
        self.assertIn(
            "x509_hash:cIPUuz0YSWx4RxTKJXF3VCCh2oWL3HD2Knjjgd_vKRo",
            config["trusted_verifiers"],
        )
        root = "fixtures/trusted-roots/sirosid-gdc-test-ca.pem"
        self.assertIn(root, config["trusted_verifier_roots"])
        self.assertTrue((ROOT / root).is_file())

    def test_gdc_pin_has_a_local_epoch_tag_and_digest_provenance(self):
        text = (ROOT / "environments" / "gdc.yaml").read_text()
        image = yaml.safe_load(text)["images"]["siros-verifier"]
        # The pin is either a LOCAL BUILD (local-<epoch>, the unmerged-PR
        # pins) or a MIRRORED RELEASE (vX.Y.Z) - both shapes are in this
        # file's history.
        self.assertRegex(
            image,
            r"^registry\.fly\.io/sirosid-gdc-siros-verifier:(local-[1-9][0-9]*|v[0-9]+\.[0-9]+\.[0-9]+)$",
        )
        # Either way the pin's comment block carries a sha256 digest as its
        # provenance: a local build documents its image digest + build
        # recipe directly above the pin; a mirrored release documents the
        # source image digest in its dated re-pin entry. A pin with no
        # digest nearby is an unverifiable pin.
        pin_at = text.index(f"siros-verifier: {image}\n")
        self.assertRegex(
            text[:pin_at][-2500:],
            r"sha256:[0-9a-f]{64}",
            "the pin's comment block names the image digest it was pinned from",
        )


TS12_FIXTURE = ROOT / "fixtures" / "siros-verifier-ts12"


class SirosVerifierTs12ConfigTests(unittest.TestCase):
    """fixtures/siros-verifier-ts12: the TS12 transaction-data verifier
    (EC TS12 v1.0.1) - the dedicated second siros-verifier-core app. The
    fixture is TOML 1.0 (single-line inline tables) so the WHOLE file parses
    here, unlike the shared fixture's TOML 1.1 multiline tables."""

    maxDiff = None

    def parsed(self, filename):
        return tomllib.loads((TS12_FIXTURE / filename).read_text())

    def backends(self, filename):
        return self.parsed(filename)["backend"]

    def test_exactly_one_openid4vp_backend(self):
        # siros-verifier-core's service refuses any other count
        # ("exactly one backend of type openid4vp is required") - this
        # fixture is what a second [[backend]] cannot be, which is why
        # the TS12 surface is a second APP.
        for filename in ("proxy.fly.toml", "proxy.toml"):
            backends = self.backends(filename)
            self.assertEqual(len(backends), 1, filename)
            self.assertEqual(backends[0]["type"], "openid4vp", filename)

    def test_the_transaction_data_entries_are_valid_section_4_2_objects(self):
        import base64
        import json

        for filename in ("proxy.fly.toml", "proxy.toml"):
            backend = self.backends(filename)[0]
            entries = backend["config"]["transaction_data"]
            self.assertTrue(entries, f"{filename}: no transaction_data entries")
            for entry in entries:
                decoded = json.loads(base64.urlsafe_b64decode(entry + "=" * (-len(entry) % 4)))
                # §4.2: every member REQUIRED, and nothing beyond the four
                # (the wallet's entry parse refuses unknown members).
                self.assertEqual(
                    set(decoded),
                    {"type", "credential_ids", "transaction_data_hashes_alg", "payload"},
                )
                # The wallet's engine gate admits exactly EC TS12 §4.3's
                # four types (wallet-core engine-core KNOWN_TRANSACTION_DATA_TYPES).
                self.assertIn(
                    decoded["type"],
                    {"urn:eudi:sca:payment:1", "urn:eudi:sca:login_risk_transaction:1",
                     "urn:eudi:sca:account_access:1", "urn:eudi:sca:emandate:1"},
                )
                # OpenID4VP B.3.3.1: sha-256 is the interop algorithm; the
                # verifier injects ["sha-256"] into every served entry.
                self.assertEqual(decoded["transaction_data_hashes_alg"], ["sha-256"])
                # The entry must name a credential id of the backend's own
                # DCQL query - the §4.2 arm validation refuses anything
                # else at arm.
                query_ids = {c["id"] for c in backend["config"]["dcql"]["credentials"]}
                self.assertTrue(set(decoded["credential_ids"]) <= query_ids,
                                f"{filename}: the entry names ids the query does not ask for")
                self.assertTrue(decoded["credential_ids"], "credential_ids is a non-empty array")

    def test_the_payment_payload_keeps_its_amount_through_a_reencode(self):
        import base64
        import json
        import re

        # The verifier re-encodes each entry at arm (injecting the alg
        # member), and the wallet's §4.3.1 amount rule demands exactly the
        # currency's minor-unit digits. A trailing-zero amount (100.00)
        # survives neither: JSON reads it as 100.0 and the wallet refuses
        # the entry. This is the regression guard for that class of bug -
        # json.loads/json.dumps here plays serde_json's re-encode.
        entry = self.backends("proxy.fly.toml")[0]["config"]["transaction_data"][0]
        decoded = json.loads(base64.urlsafe_b64decode(entry + "=" * (-len(entry) % 4)))
        payload = decoded["payload"]
        self.assertEqual(decoded["type"], "urn:eudi:sca:payment:1")
        # §4.3.1's REQUIRED members plus the payee's REQUIRED name/id.
        self.assertEqual(
            {"transaction_id", "date_time", "payee", "currency", "amount"},
            set(payload),
        )
        self.assertEqual(set(payload["payee"]), {"name", "id"})
        self.assertLessEqual(len(payload["transaction_id"]), 36, "§4.3.1 transaction_id is 1..36 characters")
        self.assertRegex(payload["date_time"], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$", "RFC 3339 date-time")
        self.assertEqual(payload["currency"], "EUR")
        reencoded = json.dumps(decoded, separators=(",", ":"))
        amount = re.search(r'"amount":([^,}]+)', reencoded).group(1)
        self.assertRegex(amount, r"^-?\d+(\.\d{2})?$",
                         f"the re-encoded amount {amount!r} is not a EUR amount the wallet admits "
                         "(exactly two minor-unit digits, or none at all)")

    def test_the_ui_preset_is_the_backends_own_query(self):
        # The UI arms the DEFAULT backend with the preset's DCQL; on this
        # app the preset must be exactly the backend's standing query, or
        # the §4.2 arm validation would refuse the preset's arm.
        for filename in ("proxy.fly.toml", "proxy.toml"):
            data = self.parsed(filename)
            ui = next(f for f in data["frontend"] if f["type"] == "ui")
            self.assertEqual(len(ui["config"]["presets"]), 1, filename)
            self.assertEqual(ui["config"]["presets"][0]["dcql"],
                             self.backends(filename)[0]["config"]["dcql"],
                             f"{filename}: the preset's DCQL must equal the backend's")
            self.assertNotIn("registry_url", ui["config"],
                             "the registry catalog's presets carry foreign credential ids - "
                             "the arm validation would refuse them")

    def test_the_oidc_frontend_can_reach_the_flow(self):
        # The RP-initiated arm: the OIDC frontend starts the backend's
        # standing query (it passes no DCQL of its own), so a TS12 request
        # is served on the /OIDC/authorize path too.
        for filename in ("proxy.fly.toml", "proxy.toml"):
            data = self.parsed(filename)
            oidc = [f for f in data["frontend"] if f["type"] == "oidc"]
            self.assertEqual(len(oidc), 1, filename)
            self.assertEqual(oidc[0]["config"]["clients"][0]["response_types"], ["code"], filename)

    def test_gdc_pins_the_ts12_app_and_its_wiring(self):
        text = (ROOT / "environments" / "gdc.yaml").read_text()
        config = yaml.safe_load(text)
        image = config["images"]["siros-verifier-ts12"]
        self.assertRegex(
            image,
            r"^registry\.fly\.io/sirosid-gdc-siros-verifier-ts12:(local-[1-9][0-9]*|v[0-9]+\.[0-9]+\.[0-9]+)$",
        )
        pin_at = text.index(f"siros-verifier-ts12: {image}\n")
        self.assertRegex(text[:pin_at][-3500:], r"sha256:[0-9a-f]{64}",
                         "the TS12 pin's comment names the image digest")
        self.assertIn("https://sirosid-gdc-siros-verifier-ts12.fly.dev", config["trusted_verifiers"])

    def test_gdc_sets_the_holders_standing_amr_policy(self):
        config = yaml.safe_load((ROOT / "environments" / "gdc.yaml").read_text())
        self.assertEqual(
            config["headless_holder_amr_factors"],
            "knowledge:pin_6_or_more_digits,possession:key_in_remote_wscd",
        )
        # EC TS12 §3.6: the policy must span at least two distinct
        # categories - the holder's own load-time parse refuses anything
        # less, fail-closed.
        categories = {factor.split(":")[0] for factor in config["headless_holder_amr_factors"].split(",")}
        self.assertGreaterEqual(len(categories), 2, categories)

    def test_gdc_pins_a_ts12_capable_headless_holder(self):
        config = yaml.safe_load((ROOT / "environments" / "gdc.yaml").read_text())
        # wallet-core v0.15.0 (PR #212) is the first release whose headless
        # presenter binds the served transaction data into the KB; the
        # v0.1.8 holder (wallet-core v0.14.1) predates it and refuses
        # every TS12 present.
        image = config["images"]["headless-holder"]
        self.assertRegex(image, r"^registry\.fly\.io/sirosid-gdc-headless-holder:v")
        self.assertNotRegex(image, r":v0\.1\.[0-8]$",
                             "the deployed headless holder predates the TS12 presenter (wallet-core v0.15.0)")

    def test_the_shared_fixture_stays_pre_ts12(self):
        # The shared verifier serves every UI preset (nym zkp, the registry
        # catalog) with foreign credential ids; backend-wide entries there
        # would break them all at arm. The TS12 surface lives on its own
        # app, and this pins that decision: no transaction_data member may
        # appear in the shared fixture's backend config.
        for filename in ("proxy.toml", "proxy.fly.toml"):
            text = (ROOT / "fixtures" / "siros-verifier" / filename).read_text()
            self.assertNotIn("transaction_data", text,
                             f"fixtures/siros-verifier/{filename} grew a transaction_data member - "
                             "move it to fixtures/siros-verifier-ts12 (the §4.2 arm validation "
                             "refuses every preset whose credential ids the entries do not name)")


if __name__ == "__main__":
    unittest.main()
