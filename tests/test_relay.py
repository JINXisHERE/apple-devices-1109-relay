"""Tests use synthetic records and loopback sockets, never Apple servers."""
import asyncio
import unittest
from unittest.mock import patch

import relay


def tls_record(payload, content_type=23):
    return bytes((content_type, 3, 3)) + len(payload).to_bytes(2, "big") + payload


class RecordingWriter:
    def __init__(self):
        self.events = []

    def write(self, data):
        self.events.append(("write", data))

    async def drain(self):
        self.events.append(("drain",))

    def write_eof(self):
        self.events.append(("eof",))


def reader_for(data):
    reader = asyncio.StreamReader()
    reader.feed_data(data)
    reader.feed_eof()
    return reader


class RelayTests(unittest.IsolatedAsyncioTestCase):
    async def test_coalesced_records_delivered_separately_and_unchanged(self):
        records = [tls_record(b"handshake", 22), tls_record(b"\x00\xff"), tls_record(b"")]
        writer = RecordingWriter()

        async def record_delay(seconds):
            writer.events.append(("delay", seconds))

        with patch.object(relay.asyncio, "sleep", record_delay):
            count = await relay.download(reader_for(b"".join(records)), writer)

        expected = []
        for record in records:
            expected += [("write", record), ("drain",), ("delay", relay.RECORD_DELAY)]
        self.assertEqual(writer.events, expected + [("eof",)])
        self.assertEqual(count, len(records))

    async def test_fragmented_header_and_body(self):
        record = tls_record(bytes(range(256)))
        reader = asyncio.StreamReader()
        writer = RecordingWriter()
        task = asyncio.create_task(relay.download(reader, writer))
        for piece in (record[:2], record[2:5], record[5:40], record[40:]):
            reader.feed_data(piece)
            await asyncio.sleep(0)
        reader.feed_eof()
        self.assertEqual(await asyncio.wait_for(task, 2), 1)
        self.assertEqual(writer.events, [("write", record), ("drain",), ("eof",)])

    async def test_rejects_truncated_headers_and_payloads(self):
        for data in (b"\x17\x03", tls_record(b"payload")[:-1]):
            with self.subTest(data=data):
                writer = RecordingWriter()
                with self.assertRaises(ValueError):
                    await relay.download(reader_for(data), writer)
                self.assertEqual(writer.events, [])

    async def test_rejects_oversize_and_invalid_header(self):
        for data in (b"\x17\x03\x03\xff\xff", b"HTTP/"):
            with self.subTest(data=data):
                writer = RecordingWriter()
                with self.assertRaises(ValueError):
                    await relay.download(reader_for(data), writer)
                self.assertEqual(writer.events, [])

    async def test_upload_bytes_unchanged(self):
        data = bytes(range(256)) * 300
        writer = RecordingWriter()
        await relay.upload(reader_for(data), writer)
        self.assertEqual(b"".join(e[1] for e in writer.events if e[0] == "write"), data)
        self.assertEqual(writer.events[-1], ("eof",))

    async def test_clean_eof(self):
        writer = RecordingWriter()
        self.assertEqual(await relay.download(reader_for(b""), writer), 0)
        self.assertEqual(writer.events, [("eof",)])

    async def test_loopback_bridge_preserves_bidirectional_bytes(self):
        request = b"\x16\x03\x01\x00\x04test"
        response = tls_record(b"one", 22) + tls_record(b"two")
        received = asyncio.get_running_loop().create_future()
        finished = asyncio.get_running_loop().create_future()

        async def fake_apple(reader, writer):
            try:
                received.set_result(await reader.read())
                writer.write(response)
                await writer.drain()
                writer.write_eof()
            finally:
                await relay.close(writer)

        apple_server = await asyncio.start_server(fake_apple, "127.0.0.1", 0)
        apple_port = apple_server.sockets[0].getsockname()[1]

        async def fake_relay(reader, writer):
            apple_reader, apple_writer = await asyncio.open_connection("127.0.0.1", apple_port)
            try:
                finished.set_result(await relay.bridge(reader, writer, apple_reader, apple_writer))
            finally:
                await relay.close(apple_writer)
                await relay.close(writer)

        relay_server = await asyncio.start_server(fake_relay, "127.0.0.1", 0)
        async with apple_server, relay_server:
            port = relay_server.sockets[0].getsockname()[1]
            reader, writer = await asyncio.open_connection("127.0.0.1", port)
            try:
                writer.write(request)
                await writer.drain()
                writer.write_eof()
                self.assertEqual(await asyncio.wait_for(reader.read(), 3), response)
                self.assertEqual(await asyncio.wait_for(received, 3), request)
                self.assertEqual(await asyncio.wait_for(finished, 3), 2)
            finally:
                await relay.close(writer)


if __name__ == "__main__":
    unittest.main()
