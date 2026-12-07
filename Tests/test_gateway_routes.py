import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
HOST = "192.0.2.231"
OLD = "192.0.2.1"
NEW = "192.0.2.2"


class GatewayRouteTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.table = self.root / "table"
        self.table.touch()
        self.state = self.root / "lease"
        self.wrapper = self.root / "vpnc-script"
        self.bin = self.root / "bin"
        self.bin.mkdir()
        source = (ROOT / "App/Resources/OpenConnectVPNScript.sh").read_text()
        self.wrapper.write_text(source.replace("export PATH=", f"export PATH={self.bin}:")
                                .replace("/Library/PrivilegedHelperTools/com.max.openconnectnative.gateway", str(self.state)))
        self.wrapper.chmod(0o755)
        self.tool("netstat", 'cat "$TABLE"')
        self.tool("CiscoConnectHelper", '[ "$1" = --uplink-router ] && echo "$UPLINK"')
        self.tool("route", '''
case "$2" in
  add) test "$3 $4" = "-host -proto2" && test ! -s "$TABLE" || exit 1
       echo "$5 $6 UGHS2 en0" > "$TABLE" ;;
  delete) test -z "$FAIL_DELETE" && grep -q "^$4 $5 UGHS2 " "$TABLE" || exit 1
          : > "$TABLE" ;;
  *) exit 2 ;;
esac''')

    def tool(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/sh\n" + body + "\n")
        path.chmod(0o755)

    def invoke(self, *args, uplink=OLD, ok=True, fail_delete=""):
        result = subprocess.run([self.wrapper, *args], capture_output=True,
                                env=dict(os.environ, TABLE=str(self.table), UPLINK=uplink, FAIL_DELETE=fail_delete))
        self.assertEqual(result.returncode == 0, ok, result.stderr)

    def test_reconnect_and_disconnect_after_network_change(self):
        self.invoke("gateway-add", HOST, OLD)
        self.invoke("gateway-add", HOST, OLD, uplink=NEW)
        self.assertEqual(self.table.read_text().split()[:2], [HOST, NEW])
        self.invoke("gateway-remove", uplink=OLD)
        self.assertFalse(self.state.exists())
        self.assertEqual(self.table.read_text(), "")

    def test_recover_after_crash_or_missing_route(self):
        self.invoke("gateway-add", HOST, OLD)
        self.invoke("gateway-remove", fail_delete="yes", ok=False)
        self.assertTrue(self.state.exists())
        self.invoke("gateway-remove")
        self.assertFalse(self.state.exists())
        self.state.write_text(f"{HOST} {OLD}\n")
        self.invoke("gateway-remove")
        self.assertFalse(self.state.exists())

    def test_foreign_and_replaced_routes(self):
        foreign = f"{HOST} {OLD} UGHS en0\n"
        self.table.write_text(foreign)
        self.invoke("gateway-add", HOST, NEW)
        self.assertFalse(self.state.exists())
        self.assertEqual(self.table.read_text(), foreign)
        self.state.write_text(f"{HOST} {OLD}\n")
        self.invoke("gateway-remove")
        self.assertEqual(self.table.read_text(), foreign)
        different = f"{HOST} {NEW} UGHS2 en0\n"
        self.table.write_text(different)
        self.state.write_text(f"{HOST} {OLD}\n")
        self.invoke("gateway-remove")
        self.assertEqual(self.table.read_text(), different)
