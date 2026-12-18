# Copyright 2026 XMOS LIMITED.
# This Software is subject to the terms of the XMOS Public Licence: Version 1.

"""The IPv4 stack of the application on a host: TCP framing, split HTTP
input and response retransmission, DHCP, mDNS, ICMP echo and ARP.

Needs a C compiler, and lib_uip with its uIP submodule alongside this
repository or at LIB_UIP_DIR."""

import ctypes as C
import os
from pathlib import Path
import re
import signal
import socket
import struct
import subprocess
import tempfile
import unittest


TESTS = Path(__file__).resolve().parent
SRC = TESTS.parent / "app_an02062/src"
LIB_UIP = Path(os.environ.get("LIB_UIP_DIR", TESTS.parents[1] / "lib_uip"))
UIP = LIB_UIP / "third_party/uip/uip"  # A git submodule of lib_uip.
BUFFERS = int(re.search(r"#define NCM_UIP_BUFFERS (\d+)",
                        (SRC / "eth_tcp/ncm_uip.h").read_text())[1])
SERVER = socket.inet_aton("169.254.85.85")
CLIENT = socket.inet_aton("169.254.170.170")
SERVER_MAC = b"\x00\x22\x97\x08\xa0\x02"
CLIENT_MAC = b"\x00\x22\x97\x08\xa0\x03"
BROADCAST_MAC = b"\xff" * 6
MDNS_GROUP = bytes([224, 0, 0, 251])
MDNS_MAC = b"\x01\x00\x5e\x00\x00\xfb"
NAME = b"\x08xmos-ncm\x05local\x00"


def checksum(packet):
    packet += b"\0" if len(packet) % 2 else b""
    total = sum(struct.unpack(f"!{len(packet) // 2}H", packet))
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return ~total & 0xFFFF


def tcp(seq, ack, flags, data=b"", port=54321, options=b""):
    offset = (5 + len(options) // 4) << 4
    segment = struct.pack("!HHIIBBHHH", port, 80, seq, ack, offset, flags, 8192, 0, 0) + options + data
    check = checksum(CLIENT + SERVER + struct.pack("!HH", 6, len(segment)) + segment)
    segment = segment[:16] + struct.pack("!H", check) + segment[18:]
    return ip_frame(6, CLIENT, SERVER, segment)


def ip_frame(protocol, source, destination, payload, ttl=64):
    ip = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(payload), 0, 0, ttl, protocol, 0,
                     source, destination)
    ip = ip[:10] + struct.pack("!H", checksum(ip)) + ip[12:]
    return SERVER_MAC + CLIENT_MAC + b"\x08\x00" + ip + payload


def udp(source, destination, source_port, destination_port, data):
    datagram = struct.pack("!HHHH", source_port, destination_port, 8 + len(data), 0) + data
    check = checksum(source + destination + struct.pack("!HH", 17, len(datagram)) + datagram)
    datagram = datagram[:6] + struct.pack("!H", check or 0xFFFF) + datagram[8:]
    return ip_frame(17, source, destination, datagram)


def dhcp(message_type, flags=0):
    """A DHCP message from a host which has no address."""
    bootp = struct.pack("!BBBBIHH4s4s4s4s16s64s128s4s", 1, 1, 6, 0, 0x12345678, 3, flags,
                        bytes(4), bytes(4), bytes(4), bytes(4), CLIENT_MAC, b"", b"",
                        bytes([99, 130, 83, 99]))
    options = bytes([55, 3, 1, 3, 6, 0, 53, 1, message_type, 255])
    return udp(bytes(4), b"\xff" * 4, 68, 67, bootp + options)


def mdns_query(*names, destination=MDNS_GROUP, flags=0):
    questions = b"".join(name + struct.pack("!HH", 1, 1) for name in names)
    header = struct.pack("!HHHHHH", 0, flags, len(names), 0, 0, 0)
    return udp(CLIENT, destination, 5353, 5353, header + questions)


def arp(opcode, sender, target):
    return (BROADCAST_MAC + CLIENT_MAC + bytes([8, 6, 0, 1, 8, 0, 6, 4, 0, opcode]) +
            CLIENT_MAC + sender + bytes(6) + target)


class Network(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        output = Path(cls.tmp.name) / "network.so"
        # As the application is built, with its uip_conf.h for lib_uip. uIP is
        # built as it is, warnings and all.
        sources = [SRC / "eth_tcp/ncm_uip.c", SRC / "eth_tcp/dhcp.c", SRC / "eth_tcp/mdns.c",
                   SRC / "arp.c", TESTS / "addresses.c"]
        includes = [f"-I{path}" for path in (SRC, SRC / "eth_tcp", LIB_UIP / "lib_uip/api",
                                             TESTS / "include")]
        flags = ["-std=gnu99", "-fPIC", "-D__uip_conf_h_exists__", *includes]
        uip = Path(cls.tmp.name) / "uip.o"
        subprocess.run(["cc", *flags, "-w", "-c", str(UIP / "uip.c"), "-o", str(uip)], check=True)
        subprocess.run(["cc", *flags, "-shared", "-Wall", "-Wextra", "-Werror",
                        *map(str, sources), str(uip), "-o", str(output)], check=True)
        cls.lib = C.CDLL(str(output))
        cls.lib.ncm_uip_input.argtypes = C.c_char_p, C.c_uint, C.c_void_p, C.c_uint, C.c_char_p
        cls.lib.ncm_uip_announce.argtypes = C.c_void_p, C.c_uint, C.c_char_p
        cls.lib.arpProcess.argtypes = C.c_char_p, C.c_uint, C.c_void_p, C.POINTER(C.c_uint)
        cls.lib.ncm_uip_response_body.restype = C.c_void_p
        cls.lib.ncm_uip_set_response.argtypes = C.c_char_p, C.c_uint, C.c_char_p, C.c_uint
        cls.lib.ncm_uip_set_static_response.argtypes = C.c_char_p, C.c_char_p, C.c_uint

    def setUp(self):
        self.server_ip = C.c_int.in_dll(self.lib, "ipAddressServer")
        self.client_ip = C.c_int.in_dll(self.lib, "ipAddressClient")
        self.server_ip.value = int.from_bytes(SERVER, "big", signed=True)
        self.client_ip.value = int.from_bytes(CLIENT, "big", signed=True)
        self.lib.ncm_uip_reset()
        self.frame = C.create_string_buffer(1514)
        self.request = C.create_string_buffer(1460)

    def send(self, packet):
        n = self.lib.ncm_uip_input(packet, len(packet), self.frame,
                                   int.from_bytes(SERVER, "big"), SERVER_MAC)
        return self.frame.raw[:n]

    def test_split_request_and_retransmit_once(self):
        seq = 1024
        syn_ack = self.send(tcp(seq, 0, 2))
        self.assertEqual(syn_ack[47], 0x12)
        ack = int.from_bytes(syn_ack[38:42], "big") + 1
        seq += 1
        self.send(tcp(seq, ack, 0x10))
        part = b"POST /voice?reset=1 HTTP/1.0\r\nContent-Len"
        part2 = b"gth: 3\r\n\r\n"
        for body in (part, part2, b"yes"):
            packet = tcp(seq, ack, 0x18, body)
            self.send(packet)
            seq += len(body)
            length = self.lib.ncm_uip_take_request(self.request)
            if body != b"yes":
                self.assertEqual(length, 0)
        self.assertEqual(self.request.raw[:length], part + part2 + b"yes")

        body = bytes(range(100)) * 11
        header = (b"HTTP/1.0 200 OK\r\nContent-Length: 1100\r\nX-Test: " + b"A" * 70 + b"\r\n\r\n")
        response = header + body
        slot_body = self.lib.ncm_uip_response_body()
        C.memmove(slot_body, body, len(body))
        self.lib.ncm_uip_set_response(header, len(header), C.cast(slot_body, C.c_char_p), len(body))
        n = self.lib.ncm_uip_flush(self.frame)
        initial = self.frame.raw[:n]
        # The SYN has no MSS option, so the first segment uses the IPv4 default.
        self.assertEqual(initial[54:], response[:536])

        # The peer loses the first response; timer-driven recovery resends the
        # stored bytes and never calls the HTTP dispatcher a second time.
        for _ in range(8 * 8):
            n = self.lib.ncm_uip_tick(self.frame)
            if n:
                break
        self.assertGreater(n, 54)
        self.assertEqual(self.frame.raw[54:n], response[:536])
        self.assertEqual(self.frame.raw[38:42], initial[38:42])
        self.assertEqual(self.lib.ncm_uip_take_request(self.request), 0)
        for offset in range(536, len(response), 536):
            segment = self.send(tcp(seq, ack + offset, 0x10))
            self.assertEqual(segment[54:], response[offset:offset + 536])
            self.assertEqual(int.from_bytes(segment[38:42], "big"), ack + offset)
        fin = self.send(tcp(seq, ack + len(response), 0x10))
        self.assertEqual(fin[47], 0x11)

    def test_request_with_tcp_options(self):
        syn_ack = self.send(tcp(1024, 0, 2))
        self.assertEqual(syn_ack[47], 0x12)
        ack = int.from_bytes(syn_ack[38:42], "big") + 1
        self.send(tcp(1025, ack, 0x10))

        request = b"GET / HTTP/1.0\r\n\r\n"
        options = b"\x01" * 4  # Four TCP NOP options before the HTTP payload.
        self.send(tcp(1025, ack, 0x18, request, options=options))

        length = self.lib.ncm_uip_take_request(self.request)
        self.assertEqual(self.request.raw[:length], request)

    def test_request_limits_and_reuse(self):
        for port, field, expected in (
            (50001, b"Content-Length: 3000", b"413 "),
            (50002, b"Content-Length : 3", b"400 "),
            (50003, b"Content-Length: 0\r\nContent-Length: 0", b"400 "),
        ):
            syn_ack = self.send(tcp(1024, 0, 2, port=port))
            ack = int.from_bytes(syn_ack[38:42], "big") + 1
            self.send(tcp(1025, ack, 0x10, port=port))
            reply = self.send(tcp(1025, ack, 0x18, b"POST /mcp HTTP/1.0\r\n" + field + b"\r\n\r\n", port))
            self.assertTrue(reply[54:].startswith(b"HTTP/1.0 " + expected), reply)
            self.assertEqual(self.lib.ncm_uip_take_request(self.request), 0)
            self.send(tcp(1025, ack, 0x04, port=port))

    def connect(self, port):
        syn_ack = self.send(tcp(1024, 0, 2, port=port))
        self.assertEqual(syn_ack[47], 0x12)
        ack = int.from_bytes(syn_ack[38:42], "big") + 1
        self.send(tcp(1025, ack, 0x10, port=port))
        return ack

    def test_request_waits_for_a_shared_buffer(self):
        # Every connection can be open at once: an idle one holds no buffer.
        ports = range(51000, 51008)
        acks = {port: self.connect(port) for port in ports}
        partial = b"GET / HTTP/1.0\r\n"
        for port in ports[:BUFFERS]:
            reply = self.send(tcp(1025, acks[port], 0x18, partial, port))
            self.assertEqual(reply[47], 0x10)

        # With every buffer in use, one more request is left unacknowledged.
        request = b"GET /voice HTTP/1.0\r\n\r\n"
        waiting = tcp(1025, acks[ports[BUFFERS]], 0x18, request, ports[BUFFERS])
        self.assertEqual(self.send(waiting), b"")
        self.assertEqual(self.lib.ncm_uip_take_request(self.request), 0)

        # Completing one exchange frees its buffer.
        seq = 1025 + len(partial)
        self.send(tcp(seq, acks[ports[0]], 0x18, b"\r\n", ports[0]))
        self.assertEqual(self.lib.ncm_uip_take_request(self.request), len(partial) + 2)
        header = b"HTTP/1.0 200 OK\r\nContent-Length: 0\r\n\r\n"
        self.lib.ncm_uip_set_response(header, len(header), b"", 0)
        n = self.lib.ncm_uip_flush(self.frame)
        self.assertEqual(self.frame.raw[54:n], header)
        self.assertEqual(self.send(waiting), b"")
        fin = self.send(tcp(seq + 2, acks[ports[0]] + len(header), 0x10, port=ports[0]))
        self.assertEqual(fin[47], 0x11)

        # The client's retransmission is then accepted, exactly once.
        self.assertEqual(self.send(waiting)[47], 0x10)
        length = self.lib.ncm_uip_take_request(self.request)
        self.assertEqual(self.request.raw[:length], request)
        self.assertEqual(self.send(waiting)[47], 0x10)
        self.assertEqual(self.lib.ncm_uip_take_request(self.request), 0)

    def test_static_response_holds_no_buffer(self):
        ports = range(52000, 52001 + BUFFERS)
        acks = {port: self.connect(port) for port in ports}
        port, ack = ports[0], acks[ports[0]]
        request = b"GET /voice.js HTTP/1.0\r\n\r\n"
        # The frame can be processed where it is, and is replaced by the request.
        C.memmove(self.frame, tcp(1025, ack, 0x18, request, port), 54 + len(request))
        n = self.lib.ncm_uip_input(self.frame, 54 + len(request), self.frame,
                                   int.from_bytes(SERVER, "big"), SERVER_MAC)
        self.assertEqual(self.frame.raw[47], 0x10)
        self.assertEqual(self.lib.ncm_uip_take_request(self.frame), len(request))
        self.assertEqual(self.frame.raw[:len(request)], request)

        body = bytes(range(32, 127)) * 14
        response = (b"HTTP/1.0 200 OK\r\nContent-Type: application/javascript\r\n"
                    b"Cache-Control: no-store\r\nContent-Length: 1330\r\n\r\n" + body)
        self.lib.ncm_uip_set_static_response(b"application/javascript", body, len(body))
        n = self.lib.ncm_uip_flush(self.frame)
        initial = self.frame.raw[:n]
        self.assertEqual(initial[54:], response[:536])

        # Its buffer is free at once: every buffer can take another request.
        for other in ports[1:]:
            reply = self.send(tcp(1025, acks[other], 0x18, b"GET / HTTP/1.0\r\n", other))
            self.assertEqual(reply[47], 0x10)

        # A lost segment is sent again from the same storage.
        for _ in range(8 * 8):
            n = self.lib.ncm_uip_tick(self.frame)
            if n and self.frame.raw[36:38] == port.to_bytes(2, "big"):
                break
        self.assertEqual(self.frame.raw[:n], initial[:18] + self.frame.raw[18:20] + initial[20:24] +
                         self.frame.raw[24:26] + initial[26:])
        seq = 1025 + len(request)
        for offset in range(536, len(response), 536):
            segment = self.send(tcp(seq, ack + offset, 0x10, port=port))
            self.assertEqual(segment[54:], response[offset:offset + 536])
        fin = self.send(tcp(seq, ack + len(response), 0x10, port=port))
        self.assertEqual(fin[47], 0x11)
        self.assertEqual(self.lib.ncm_uip_take_request(self.request), 0)

    def test_static_response_over_64k_with_header(self):
        # Regression: a 65,535-byte body plus its HTTP header exceeds 16 bits,
        # which previously wrapped state->sent and never reached total.
        port = 52050
        syn_ack = self.send(tcp(1024, 0, 2, port=port, options=bytes([2, 4, 0x05, 0xb4])))
        ack = int.from_bytes(syn_ack[38:42], "big") + 1
        self.send(tcp(1025, ack, 0x10, port=port))
        request = b"GET /big HTTP/1.0\r\n\r\n"
        self.send(tcp(1025, ack, 0x18, request, port))
        self.assertEqual(self.lib.ncm_uip_take_request(self.request), len(request))

        body = bytes(i & 0xff for i in range(65535))
        header = (b"HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\n"
                  b"Cache-Control: no-store\r\nContent-Length: 65535\r\n\r\n")
        expected = header + body
        self.lib.ncm_uip_set_static_response(b"text/plain", body, len(body))
        n = self.lib.ncm_uip_flush(self.frame)
        received = bytearray(self.frame.raw[54:n])
        seq = 1025 + len(request)
        while len(received) < len(expected):
            segment = self.send(tcp(seq, ack + len(received), 0x10, port=port))
            self.assertGreater(len(segment), 54)
            received.extend(segment[54:])
        self.assertEqual(bytes(received), expected)
        fin = self.send(tcp(seq, ack + len(expected), 0x10, port=port))
        self.assertEqual(fin[47], 0x11)

    def test_malformed_syn_options(self):
        # uIP 1.0 loops for ever on the first of these (CVE-2020-13988). The
        # checks are in uIP: the adapter passes on the options as they are.
        signal.alarm(10)
        self.addCleanup(signal.alarm, 0)
        for port, options, mss in ((52100, bytes([1, 1, 3, 0xfe]), 536),
                                   (52101, bytes([1, 3, 0xff, 0]), 536),
                                   (52102, bytes([2, 4, 0, 0]), 536),
                                   (52103, bytes([2, 4, 0x05, 0xb4]), 1460)):
            syn_ack = self.send(tcp(1024, 0, 2, port=port, options=options))
            self.assertEqual(syn_ack[47], 0x12)
            ack = int.from_bytes(syn_ack[38:42], "big") + 1
            self.send(tcp(1025, ack, 0x10, port=port))
            request = b"GET /voice.js HTTP/1.0\r\n\r\n"
            self.send(tcp(1025, ack, 0x18, request, port))
            self.assertEqual(self.lib.ncm_uip_take_request(self.request), len(request))
            body = bytes(2000)
            self.lib.ncm_uip_set_static_response(b"text/plain", body, len(body))
            n = self.lib.ncm_uip_flush(self.frame)
            self.assertEqual(n - 54, mss)

    def test_partial_request_expires(self):
        syn_ack = self.send(tcp(1024, 0, 2))
        ack = int.from_bytes(syn_ack[38:42], "big") + 1
        self.send(tcp(1025, ack, 0x10))
        seq = 1025
        for _ in range(20):
            self.send(tcp(seq, ack, 0x18, b"X"))
            seq += 1
            for _ in range(8):
                length = self.lib.ncm_uip_tick(self.frame)
                if length:
                    self.assertEqual(self.frame.raw[47], 0x14)
                    self.assertEqual(self.lib.ncm_uip_take_request(self.request), 0)
                    return
        self.fail("incomplete request did not expire")


    def check_udp(self, reply, mac, destination, source_port, destination_port, ttl):
        """Checks the headers of a UDP frame from the device and returns its data."""
        self.assertEqual(reply[:14], mac + SERVER_MAC + b"\x08\x00")
        self.assertEqual(checksum(reply[14:34]), 0)
        self.assertEqual(reply[22], ttl)
        self.assertEqual(reply[23], 17)
        self.assertEqual(reply[26:34], SERVER + destination)
        self.assertEqual(struct.unpack("!HHH", reply[34:40]),
                         (source_port, destination_port, len(reply) - 34))
        pseudo = SERVER + destination + struct.pack("!HH", 17, len(reply) - 34)
        self.assertEqual(checksum(pseudo + reply[34:]), 0)
        return reply[42:]

    def test_dhcp(self):
        for request, expected in ((1, 2), (3, 5)):   # DISCOVER: OFFER, REQUEST: ACK
            self.assertEqual(self.lib.dhcpReplied(), 0)
            data = self.check_udp(self.send(dhcp(request)), BROADCAST_MAC, b"\xff" * 4, 67, 68, 64)
            self.assertEqual(data[0], 2)                                  # A reply
            self.assertEqual(data[4:8], bytes.fromhex("12345678"))        # The transaction
            self.assertEqual(data[16:20], CLIENT)                         # The address offered
            self.assertEqual(data[20:24], SERVER)
            self.assertEqual(data[28:34], CLIENT_MAC)
            self.assertEqual(data[236:240], bytes([99, 130, 83, 99]))
            self.assertEqual(data[240:], bytes([53, 1, expected, 51, 4, 0, 0, 1, 0, 54, 4]) +
                             SERVER + bytes([1, 4, 255, 255, 0, 0, 255]))
            self.assertEqual(self.lib.dhcpReplied(), 1)
        # Other messages, and one which is too short for its options, get no reply.
        self.assertEqual(self.send(dhcp(8)), b"")
        self.assertEqual(self.send(dhcp(1)[:14 + 20 + 8 + 239]), b"")
        self.assertEqual(self.lib.dhcpReplied(), 0)

    def check_mdns(self, reply):
        data = self.check_udp(reply, MDNS_MAC, MDNS_GROUP, 5353, 5353, 255)
        a_record = NAME + struct.pack("!HHIH", 1, 0x8001, 255, 4) + SERVER
        nsec = NAME + struct.pack("!HHIH", 47, 0x8001, 255, 5) + bytes([0xC0, 12, 0, 1, 0x40])
        self.assertEqual(data, struct.pack("!HHHHHH", 0, 0x8400, 0, 1, 0, 1) + a_record + nsec)

    def test_mdns(self):
        self.check_mdns(self.send(mdns_query(NAME)))
        # In any case, as a later question, and sent to the device alone.
        other = b"\x05other\x05local\x00"
        self.check_mdns(self.send(mdns_query(other, b"\x08XMOS-ncm\xc0\x12")))
        self.check_mdns(self.send(mdns_query(NAME, destination=SERVER)))
        # Not another name, a response, or a name which never ends.
        self.assertEqual(self.send(mdns_query(other)), b"")
        self.assertEqual(self.send(mdns_query(NAME, flags=0x8400)), b"")
        self.assertEqual(self.send(mdns_query(b"\xc0\x0c")), b"")
        # Nor what is sent to another group.
        self.assertEqual(self.send(mdns_query(NAME, destination=bytes([224, 0, 0, 252]))), b"")

    def test_mdns_announcement(self):
        n = self.lib.ncm_uip_announce(self.frame, int.from_bytes(SERVER, "big"), SERVER_MAC)
        self.check_mdns(self.frame.raw[:n])

    def test_ping(self):
        echo = bytes([8, 0, 0, 0, 0x12, 0x34, 0, 1]) + b"abcdefgh"
        echo = echo[:2] + struct.pack("!H", checksum(echo)) + echo[4:]
        reply = self.send(ip_frame(1, CLIENT, SERVER, echo))
        self.assertEqual(reply[:14], CLIENT_MAC + SERVER_MAC + b"\x08\x00")
        self.assertEqual(reply[26:34], SERVER + CLIENT)
        self.assertEqual(reply[34], 0)
        self.assertEqual(checksum(reply[34:]), 0)
        self.assertEqual(reply[38:], echo[4:])

    def test_other_frames(self):
        # Fragments, IP options, a short frame and another protocol are dropped.
        frame = bytearray(mdns_query(NAME))
        frame[20] = 0x20
        self.assertEqual(self.send(bytes(frame)), b"")
        frame = bytearray(mdns_query(NAME))
        frame[14] = 0x46
        self.assertEqual(self.send(bytes(frame)), b"")
        self.assertEqual(self.send(mdns_query(NAME)[:40]), b"")
        self.assertEqual(self.send(ip_frame(47, CLIENT, SERVER, bytes(20))), b"")

    def arp(self, packet):
        announce = C.c_uint(0)
        n = self.lib.arpProcess(packet, len(packet), self.frame, C.byref(announce))
        return self.frame.raw[:n], announce.value

    def check_arp(self, reply, opcode, target):
        self.assertEqual(reply, BROADCAST_MAC + SERVER_MAC + bytes([8, 6, 0, 1, 8, 0, 6, 4, 0, opcode]) +
                         SERVER_MAC + self.server_ip.value.to_bytes(4, "big", signed=True) +
                         bytes(6) + target)

    def test_arp(self):
        # A request for the address of the device.
        reply, announce = self.arp(arp(1, CLIENT, SERVER))
        self.check_arp(reply, 2, CLIENT)
        self.assertEqual(announce, 0)
        # Not for another address, and not a short frame.
        self.assertEqual(self.arp(arp(1, CLIENT, bytes([169, 254, 1, 2]))), (b"", 0))
        self.assertEqual(self.arp(arp(1, CLIENT, SERVER)[:41]), (b"", 0))

    def test_arp_host_announces_its_address(self):
        # The host chose its own address: it is followed, and the device
        # announces its address and then its name.
        chosen = bytes([169, 254, 25, 163])
        reply, announce = self.arp(arp(1, chosen, chosen))
        self.check_arp(reply, 1, SERVER)
        self.assertEqual(announce, 1)
        self.assertEqual(self.client_ip.value.to_bytes(4, "big", signed=True), chosen)
        # The host took the address of the device, which moves to the next.
        reply, announce = self.arp(arp(1, SERVER, SERVER))
        moved = SERVER[:3] + bytes([SERVER[3] + 1])
        self.assertEqual(self.server_ip.value.to_bytes(4, "big", signed=True), moved)
        self.check_arp(reply, 1, moved)
        # uIP then answers at the new address.
        n = self.lib.ncm_uip_announce(self.frame, int.from_bytes(moved, "big"), SERVER_MAC)
        self.assertEqual(self.frame.raw[26:30], moved)
        self.assertEqual(self.frame.raw[n - 35:n - 31], moved)     # In its A record


if __name__ == "__main__":
    unittest.main()
