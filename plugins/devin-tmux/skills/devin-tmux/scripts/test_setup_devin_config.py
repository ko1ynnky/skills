"""python3 -m unittest discover -s <this folder> -p 'test_*.py'"""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SETUP = os.path.join(HERE, "setup-devin-config.py")
HOOK = os.path.join(HERE, "approve-safe-commands.py")
spec = importlib.util.spec_from_file_location("setup", SETUP)
setup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(setup)


class SetupKeepsTheUsersSettingsAndAddsWhatIsMissing(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = self.tmp.name
        self.config = os.path.join(self.home, ".config", "devin", "config.json")
        self.rules = os.path.join(self.home, ".codeium", "windsurf", "memories", "global_rules.md")
        os.makedirs(os.path.dirname(self.config))
        os.makedirs(os.path.dirname(self.rules))

    def tearDown(self):
        self.tmp.cleanup()

    def run_setup(self):
        out = subprocess.run([sys.executable, SETUP, HOOK], capture_output=True, text=True,
                             env={**os.environ, "HOME": self.home, "XDG_CONFIG_HOME": os.path.join(self.home, ".config")})
        self.assertEqual(out.returncode, 0, out.stderr)
        return out.stdout

    def test_adds_the_hook_and_deny_rules_and_keeps_the_users_own(self):
        with open(self.config, "w") as f:
            json.dump({"agent": {"model": "x"}, "permissions": {"allow": ["Exec(docker exec db)"],
                                                                 "deny": ["Exec(supabase db reset)"]}}, f)
        with open(self.rules, "w") as f:
            f.write("# My rules\n- answer in Japanese\n")
        self.run_setup()
        with open(self.config) as f:
            config = json.load(f)
        self.assertEqual(config["agent"], {"model": "x"})
        self.assertEqual(config["permissions"]["allow"], ["Exec(docker exec db)"])
        self.assertEqual(config["permissions"]["deny"][0], "Exec(supabase db reset)")
        self.assertTrue(set(setup.BASE_DENY) <= set(config["permissions"]["deny"]))
        hooks = config["hooks"]["PermissionRequest"]
        self.assertEqual(hooks[0]["hooks"][0]["command"], f"python3 {os.path.abspath(HOOK)}")
        with open(self.rules) as f:
            rules = f.read()
        self.assertTrue(rules.startswith("# My rules\n- answer in Japanese\n"))
        self.assertIn(setup.RULES_START, rules)

    def test_a_second_run_changes_nothing(self):
        self.run_setup()
        with open(self.config) as f, open(self.rules) as g:
            before = (f.read(), g.read())
        out = self.run_setup()
        with open(self.config) as f, open(self.rules) as g:
            self.assertEqual((f.read(), g.read()), before)
        self.assertEqual(out.count("already set up"), 2)

    def test_points_an_old_hook_entry_at_this_copy_instead_of_adding_another(self):
        with open(self.config, "w") as f:
            json.dump({"hooks": {"PermissionRequest": [{"matcher": "exec", "hooks": [
                {"type": "command", "command": "python3 /old/place/approve-safe-commands.py", "timeout": 10}]}]}}, f)
        self.run_setup()
        with open(self.config) as f:
            entries = json.load(f)["hooks"]["PermissionRequest"]
        self.assertEqual(len(entries), 1)
        self.assertEqual(entries[0]["hooks"][0]["command"], f"python3 {os.path.abspath(HOOK)}")

    def test_replaces_an_older_rules_block_instead_of_adding_a_second(self):
        with open(self.rules, "w") as f:
            f.write(f"before\n{setup.RULES_START}\nold rules\n{setup.RULES_END}\nafter\n")
        self.run_setup()
        with open(self.rules) as f:
            rules = f.read()
        self.assertEqual(rules.count(setup.RULES_START), 1)
        self.assertNotIn("old rules", rules)
        self.assertTrue(rules.startswith("before\n") and rules.endswith("after\n"))

    def test_leaves_a_broken_config_alone(self):
        with open(self.config, "w") as f:
            f.write("{not json")
        out = subprocess.run([sys.executable, SETUP, HOOK], capture_output=True, text=True,
                             env={**os.environ, "HOME": self.home, "XDG_CONFIG_HOME": os.path.join(self.home, ".config")})
        self.assertNotEqual(out.returncode, 0)
        with open(self.config) as f:
            self.assertEqual(f.read(), "{not json")


if __name__ == "__main__":
    unittest.main()
