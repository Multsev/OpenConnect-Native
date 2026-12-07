"""Adapt only Darwin's IPv4 gateway hooks in the bundled upstream script."""
from pathlib import Path
import sys


def managed_script(source: bytes) -> bytes:
    for action, command in (
        ("add", 'add'),
        ("remove", '$route_syntax_del'),
    ):
        old = f'*)\troute {command} -host "$VPNGATEWAY" $route_syntax_gw "`get_default_gw`";;'.encode()
        if source.count(old) != 1:
            raise ValueError("Unrecognized upstream IPv4 gateway hook")
        args = '"$VPNGATEWAY" "$(get_default_gw)"' if action == "add" else ""
        on_failure = 'exit 1' if action == "add" else 'echo "Gateway route cleanup deferred" >&2'
        new = f'*) "$(dirname "$0")/vpnc-script" gateway-{action} {args} || {on_failure};;'.encode()
        source = source.replace(old, new)
    return source


if __name__ == "__main__":
    Path(sys.argv[2]).write_bytes(managed_script(Path(sys.argv[1]).read_bytes()))
