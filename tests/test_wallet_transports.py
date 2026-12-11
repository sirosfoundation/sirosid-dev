"""spec.wallet_transports: the wallet-frontend's transports, its env and its
same-origin route to the wmp-engine."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from sirosid_core import deploy  # noqa: E402
from sirosid_core.assets import wallet_frontend_conf  # noqa: E402
from sirosid_core.naming import Naming  # noqa: E402
from sirosid_core.spec import InstanceSpec  # noqa: E402

# The one rendered ConfigMap wallet_frontend_env reads.
DOCS = [{"kind": "ConfigMap", "metadata": {"name": "wallet-frontend-main"}, "data": {}}]


def frontend_env(**spec):
    ctx = deploy.DeployContext(fly=None, naming=Naming(env="t"), resources=None,
                               spec=InstanceSpec(env="t", **spec), docs=DOCS)
    return deploy.wallet_frontend_env(ctx)


class WalletFrontendEnvTests(unittest.TestCase):
    def test_unset_keeps_the_frontend_default(self):
        env = frontend_env()
        self.assertEqual(env["TRANSPORT_PREFERENCE"], "websocket")
        self.assertNotIn("WMP_URL", env)
        self.assertNotIn("WMP_ENGINE", env)

    def test_the_chosen_transports_in_order(self):
        env = frontend_env(wallet_transports="core_local, websocket")
        self.assertEqual(env["ALLOWED_TRANSPORTS"], "core_local,websocket")
        self.assertEqual(env["TRANSPORT_PREFERENCE"], "core_local,websocket")
        self.assertNotIn("WMP_URL", env)

    def test_core_remote_reaches_the_engine_through_the_frontend(self):
        env = frontend_env(wallet_transports="core_remote,core_local,websocket", images={"wmp-engine": "i"})
        self.assertEqual(env["TRANSPORT_PREFERENCE"], "core_remote,core_local,websocket")
        self.assertEqual(env["WMP_URL"], "https://sirosid-t-wallet-frontend.fly.dev/wmp-engine/wmp")
        self.assertEqual(env["WMP_ENGINE"], "siros-wallet-core")


class WalletFrontendNginxTests(unittest.TestCase):
    def test_no_engine_route_by_default(self):
        self.assertNotIn("/wmp-engine/", wallet_frontend_conf("t", False, Naming(env="t")))

    def test_core_remote_routes_the_engine_same_origin(self):
        conf = wallet_frontend_conf("t", False, Naming(env="t"), wmp_engine=True)
        self.assertIn("location /wmp-engine/ {", conf)
        self.assertIn("proxy_pass http://sirosid-t-wmp-engine.internal:8780;", conf)
        # The event stream must not be buffered.
        self.assertIn("proxy_buffering off;", conf.split("location /wmp-engine/", 1)[1])


class WalletTransportsSpecTests(unittest.TestCase):
    def test_core_remote_needs_the_apps_layout(self):
        with self.assertRaises(ValueError) as cm:
            InstanceSpec(env="t", wallet_transports="core_remote", images={"wmp-engine": "i"},
                         layout="single-machine").validate()
        self.assertIn("apps layout", str(cm.exception))


if __name__ == "__main__":
    unittest.main()
