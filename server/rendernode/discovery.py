"""Bonjour/mDNS advertisement so the iPhone can find the PC on the LAN.

Advertising is best-effort: when ``zeroconf`` is not installed or no private
IPv4 address exists, the server still runs and the app can connect by manual IP.
"""

from __future__ import annotations

import ipaddress
import logging
import socket

from .config import Settings

logger = logging.getLogger("rendernode")

SERVICE_TYPE = "_rendernode._tcp.local."


def _is_private_ipv4(ip: str) -> bool:
    try:
        address = ipaddress.ip_address(ip)
    except ValueError:
        return False
    if address.version != 4:
        return False
    return not address.is_loopback and (
        address.is_private or address.is_link_local or not address.is_global
    )


def lan_ipv4_addresses() -> list[str]:
    """Private IPv4 addresses this machine can plausibly be reached on."""

    found: list[str] = []
    try:
        probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            # UDP connect sends no packets; it only selects the outgoing interface.
            probe.connect(("192.0.2.1", 9))
            candidate = probe.getsockname()[0]
            if _is_private_ipv4(candidate):
                found.append(candidate)
        finally:
            probe.close()
    except OSError:
        pass
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            candidate = str(info[4][0])
            if _is_private_ipv4(candidate) and candidate not in found:
                found.append(candidate)
    except OSError:
        pass
    return found


def _advertisable_host(host: str) -> bool:
    if host in ("0.0.0.0", "", "::"):
        return True
    try:
        return _is_private_ipv4(host.strip())
    except Exception:
        return False


class MdnsAdvertiser:
    def __init__(self, settings: Settings, server_id: str) -> None:
        self.settings = settings
        self.server_id = server_id
        self._zeroconf = None
        self._info = None

    def start(self) -> None:
        if not self.settings.mdns_enabled:
            return
        if not _advertisable_host(self.settings.host):
            return
        try:
            from zeroconf import ServiceInfo, Zeroconf
        except Exception:
            logger.warning("zeroconf is not installed; mDNS discovery is disabled (manual IP still works)")
            return
        addresses = lan_ipv4_addresses()
        if not addresses:
            logger.warning("no private IPv4 address found; mDNS discovery is disabled")
            return
        instance = f"{self.settings.server_name}-{self.server_id[:6]}".replace(".", "-")
        properties = {
            "sid": self.server_id,
            "proto": str(self.settings.protocol_version),
            "version": self.settings.version,
            "name": self.settings.server_name,
            "ip": addresses[0],
            "port": str(self.settings.port),
        }
        try:
            info = ServiceInfo(
                type_=SERVICE_TYPE,
                name=f"{instance}.{SERVICE_TYPE}",
                addresses=[ipaddress.IPv4Address(address) for address in addresses],
                port=int(self.settings.port),
                properties=properties,
                server=f"rendernode-{self.server_id[:8]}.local.",
            )
            zc = Zeroconf()
            zc.register_service(info)
            self._zeroconf = zc
            self._info = info
            logger.info("advertising %s on %s:%s", f"{instance}.{SERVICE_TYPE}", addresses, self.settings.port)
        except Exception as exc:  # pragma: no cover - network/environment dependent
            logger.warning("mDNS advertisement failed: %s", exc)

    def stop(self) -> None:
        if self._zeroconf is not None:
            try:
                if self._info is not None:
                    self._zeroconf.unregister_service(self._info)
                self._zeroconf.close()
            except Exception:  # pragma: no cover
                pass
        self._zeroconf = None
        self._info = None
