import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from sirosid_core.spec import InstanceSpec  # noqa: E402


class InstanceSpecTests(unittest.TestCase):
    def test_round_trips(self):
        s = InstanceSpec(env="x", region="arn", images={"pdp": "r/p:1"}, conformance=True,
                         trusted_issuers=["https://i"], values={"a": {"b": 1}}, bbs_secret_key="k")
        self.assertEqual(InstanceSpec.from_dict(s.to_dict()), s)

    def test_unknown_key_is_an_error_not_ignored(self):
        with self.assertRaises(ValueError) as cm:
            InstanceSpec.from_dict({"env": "x", "trusted_issuer": ["typo"]})
        self.assertIn("trusted_issuer", str(cm.exception))

    def test_wrong_type_is_rejected(self):
        with self.assertRaises(ValueError):
            InstanceSpec.from_dict({"env": "x", "conformance": "yes"})
        with self.assertRaises(ValueError):
            InstanceSpec.from_dict({"env": "x", "trusted_issuers": "https://i"})

    def test_rical_needs_both_halves(self):
        with self.assertRaises(ValueError):
            InstanceSpec(env="x", rical_provider_url="https://r").validate()
        InstanceSpec(env="x", rical_provider_url="https://r", rical_root_pem="PEM").validate()

    def test_wallet_transports_are_checked(self):
        InstanceSpec(env="x", wallet_transports="core_local,websocket").validate()
        with self.assertRaises(ValueError) as cm:
            InstanceSpec(env="x", wallet_transports="core_local,wmp").validate()
        self.assertIn("wmp", str(cm.exception))

    def test_core_remote_needs_the_wmp_engine(self):
        with self.assertRaises(ValueError) as cm:
            InstanceSpec(env="x", wallet_transports="core_remote,websocket").validate(known_components=["wmp-engine"])
        self.assertIn("wmp-engine", str(cm.exception))
        InstanceSpec(env="x", wallet_transports="core_remote,websocket",
                     images={"wmp-engine": "i"}).validate(known_components=["wmp-engine"])

    def test_unknown_image_component_rejected_when_known_set_given(self):
        with self.assertRaises(ValueError):
            InstanceSpec(env="x", images={"nope": "i"}).validate(known_components=["pdp"])
        InstanceSpec(env="x", images={"pdp": "i"}).validate(known_components=["pdp"])

    def test_secrets_are_redacted_for_display(self):
        s = InstanceSpec(env="x", bbs_secret_key="topsecret")
        self.assertNotIn("topsecret", str(s.redacted()))
        self.assertEqual(s.to_dict()["bbs_secret_key"], "topsecret")

    def test_from_dict_copies_containers(self):
        src = {"env": "x", "trusted_issuers": ["a"]}
        s = InstanceSpec.from_dict(src)
        s.trusted_issuers.append("b")
        self.assertEqual(src["trusted_issuers"], ["a"])

    def test_every_shipped_environment_validates(self):
        """`make fly-up ENV=<name>` validates the spec's images against
        fly_common.KNOWN_COMPONENTS (fly-up.py's _spec_from_args). A
        component added to sirosid_core/components.py's optional registry
        but missing from fly_common's list passes every deploy-side test
        while EVERY fly-up of an environment pinning it fails validation
        - exactly what #190's headless-holder did. Every shipped
        environment yaml must validate against the list fly-up uses.
        """
        scripts = Path(__file__).resolve().parent.parent / "scripts"
        sys.path.insert(0, str(scripts))
        from env_config import load_environment_config  # noqa: E402
        from fly_common import KNOWN_COMPONENTS  # noqa: E402

        known = {c["name"] for c in KNOWN_COMPONENTS}
        envs = sorted(p.stem for p in
                      (Path(__file__).resolve().parent.parent / "environments").glob("*.yaml"))
        self.assertTrue(envs, "no shipped environments found?")
        for env in envs:
            cfg = load_environment_config(env)
            spec = InstanceSpec(env=env, images=cfg["images"])
            spec.validate(known)  # raises ValueError naming the unknown pin


if __name__ == "__main__":
    unittest.main()
