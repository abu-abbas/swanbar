#!/usr/bin/env python3
"""CI-only link between a macOS utun interface and QEMU's Unix stream backend."""

import ctypes
import fcntl
import ipaddress
import os
import select
import socket
import struct
import subprocess
import sys

HOST = ipaddress.IPv4Address("192.168.106.1")
GUEST = ipaddress.IPv4Address("192.168.106.20")
HOST_MAC = bytes.fromhex("020000000001")
GUEST_MAC = bytes.fromhex("525400123456")
ETH_IPV4 = bytes.fromhex("0800")
UTUN_IPV4 = struct.pack("!I", socket.AF_INET)
MTU = 1500
FRAME_SIZE = MTU + 14


def open_utun():
    # Darwin's SYSPROTO_CONTROL socket and CTLIOCGINFO ioctl.
    control = socket.socket(32, socket.SOCK_DGRAM, 2)
    info = fcntl.ioctl(control, 0xC0644E03, struct.pack("=I96s", 0, b"com.apple.net.utun_control"))
    control_id = struct.unpack_from("=I", info)[0]
    address = struct.pack("=BBH7I", 32, 32, 2, control_id, 0, 0, 0, 0, 0, 0)
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.connect(control.fileno(), ctypes.c_char_p(address), len(address)) != 0:
        err = ctypes.get_errno()
        control.close()
        raise OSError(err, os.strerror(err))
    name = control.getsockopt(2, 2, 32).split(b"\0", 1)[0].decode("ascii")
    subprocess.run(
        ["/sbin/ifconfig", name, "inet", str(HOST), str(GUEST),
         "netmask", "255.255.255.255", "mtu", str(MTU), "up"],
        check=True,
    )
    print(f"{name} connects {HOST} and {GUEST} via QEMU's Unix socket", flush=True)
    return control


def is_ipv4_between(packet, source, destination):
    return (
        20 <= len(packet) <= MTU
        and packet[0] >> 4 == 4
        and packet[12:20] == source.packed + destination.packed
    )


def ethernet_from_utun(packet):
    if packet[:4] == UTUN_IPV4 and is_ipv4_between(packet[4:], HOST, GUEST):
        return GUEST_MAC + HOST_MAC + ETH_IPV4 + packet[4:]
    return None


def utun_from_ethernet(frame):
    if frame[:14] == HOST_MAC + GUEST_MAC + ETH_IPV4 and is_ipv4_between(frame[14:], GUEST, HOST):
        return UTUN_IPV4 + frame[14:]
    return None


def forward(control, peer):
    buffered = bytearray()
    while True:
        readable, _, _ = select.select((control, peer), (), ())
        if control in readable:
            frame = ethernet_from_utun(control.recv(MTU + 4))
            if frame:
                peer.sendall(struct.pack("!I", len(frame)) + frame)
        if peer in readable:
            chunk = peer.recv(65536)
            if not chunk:
                return
            buffered.extend(chunk)
            while len(buffered) >= 4:
                length = struct.unpack_from("!I", buffered)[0]
                if not 14 <= length <= FRAME_SIZE:
                    raise ValueError(f"invalid QEMU frame size: {length}")
                if len(buffered) < 4 + length:
                    break
                packet = utun_from_ethernet(buffered[4:4 + length])
                del buffered[:4 + length]
                if packet:
                    control.send(packet)


def main(socket_path):
    with open_utun() as control, socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
        server.bind(socket_path)
        server.listen(1)
        peer, _ = server.accept()
        with peer:
            forward(control, peer)


if __name__ == "__main__":
    main(sys.argv[1])
