"""Tests of the agent's decisions, which run without root and touch nothing.

Run with: python3 -m unittest discover -s guest
"""

import importlib.machinery
import importlib.util
import pathlib
import unittest

_path = pathlib.Path(__file__).with_name("vxmeta-reidentify")
_loader = importlib.machinery.SourceFileLoader("reidentify", str(_path))
_spec = importlib.util.spec_from_loader("reidentify", _loader)
agent = importlib.util.module_from_spec(_spec)
_loader.exec_module(agent)

HOSTS = "127.0.0.1 localhost\n127.0.1.1 web-1\n::1 localhost ip6-localhost\n"
ORIGIN = {"instance_id": "mch_a", "hostname": "web-1"}
FORK = {"instance_id": "mch_b", "hostname": "web-1-fork-1", "from": "pnt_p"}


class Plan(unittest.TestCase):
    def test_first_boot_records(self):
        self.assertEqual(agent.plan(None, ORIGIN, "web-1", HOSTS), agent.FIRST_BOOT)

    def test_a_fork_renews(self):
        self.assertEqual(agent.plan(ORIGIN, FORK, "web-1", HOSTS), agent.RENEW)

    def test_a_fork_of_a_point_taken_before_the_agent_ran_renews(self):
        # Nothing recorded, but the machine started from a point: its keys are its origin's.
        self.assertEqual(agent.plan(None, FORK, "web-1", HOSTS), agent.RENEW)

    def test_a_fork_of_a_fork_renews(self):
        grandchild = {"instance_id": "mch_c", "hostname": "web-1-fork-1-fork", "from": "pnt_q"}
        self.assertEqual(agent.plan(FORK, grandchild, "web-1-fork-1", HOSTS), agent.RENEW)

    def test_a_reboot_with_everything_in_place_does_nothing(self):
        self.assertEqual(agent.plan(ORIGIN, ORIGIN, "web-1", HOSTS), agent.NOTHING)

    def test_a_wrong_host_name_is_set_back(self):
        # As after a reboot where cloud-init wrote the origin's cached name.
        renewed = agent.hosts_with(HOSTS, "web-1-fork-1")
        self.assertEqual(agent.plan(FORK, FORK, "web-1", renewed), agent.NAME)

    def test_a_stale_hosts_line_is_set_back(self):
        self.assertEqual(agent.plan(FORK, FORK, "web-1-fork-1", HOSTS), agent.NAME)

    def test_a_renamed_machine_takes_its_new_name(self):
        renamed = {"instance_id": "mch_a", "hostname": "api-1"}
        self.assertEqual(agent.plan(ORIGIN, renamed, "web-1", HOSTS), agent.NAME)


class NetworkFile(unittest.TestCase):
    def test_matches_the_card_by_its_mac_address(self):
        text = agent.network_file("02:00:0a:40:00:04")
        self.assertIn("[Match]\nPermanentMACAddress=02:00:0a:40:00:04\n", text)
        self.assertIn("[Network]\nDHCP=ipv4\n", text)
        self.assertNotIn("Name=", text)

    def test_is_named_after_the_mac_address(self):
        self.assertEqual(agent.network_file_name("02:00:0a:40:00:04"), "10-vxmeta-02000a400004.network")

    def test_files_for_cards_that_are_gone_are_stale(self):
        names = ["10-vxmeta-02000a400004.network", "10-vxmeta-02000a400005.network",
                 "10-vxmeta-ens6.network", "10-netplan-ens3.network", "README"]
        self.assertEqual(
            agent.stale_network_files(names, ["02:00:0a:40:00:05"]),
            ["10-vxmeta-02000a400004.network", "10-vxmeta-ens6.network"],
        )


class Unit(unittest.TestCase):
    """systemd drops a unit's start at boot when its ordering loops back to the target that
    starts it, so the agent must never come after a unit that comes after multi-user.target."""

    def test_is_not_ordered_after_what_follows_multi_user(self):
        unit = pathlib.Path(__file__).with_name("vxmeta-reidentify.service").read_text()
        after = " ".join(line.split("=", 1)[1] for line in unit.splitlines() if line.startswith("After="))
        for late in ("cloud-init.target", "cloud-final.service", "multi-user.target", "graphical.target"):
            self.assertNotIn(late, after.split())


class HostsWith(unittest.TestCase):
    def test_replaces_the_host_line_after_localhost(self):
        self.assertEqual(
            agent.hosts_with(HOSTS, "db-1"),
            "127.0.0.1 localhost\n127.0.1.1 db-1\n::1 localhost ip6-localhost\n",
        )

    def test_adds_a_missing_host_line(self):
        self.assertEqual(
            agent.hosts_with("127.0.0.1 localhost\n", "db-1"),
            "127.0.0.1 localhost\n127.0.1.1 db-1\n",
        )

    def test_is_stable(self):
        once = agent.hosts_with(HOSTS, "db-1")
        self.assertEqual(agent.hosts_with(once, "db-1"), once)


if __name__ == "__main__":
    unittest.main()
