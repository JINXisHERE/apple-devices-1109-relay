"""Loopback-only TCP relay for the Apple Devices 1109 workaround."""
import asyncio
import socket

LISTEN_ADDRESS = "127.0.0.1"
PORT = 443
APPLE_CDN = "fcs-keys.g.aaplimg.com"
RECORD_DELAY = 0.050
MAX_RECORD = 18432  # TLS ciphertext limit (16 KiB plus 2 KiB).
MAX_CONNECTIONS = 16


async def upload(reader, writer):
    """Client to Apple: forward bytes without interpreting them."""
    while chunk := await reader.read(65536):
        writer.write(chunk)
        await writer.drain()
    writer.write_eof()


async def download(reader, writer):
    """Apple to client: deliver complete, unchanged TLS records separately."""
    records = 0
    while True:
        try:
            header = await reader.readexactly(5)
        except asyncio.IncompleteReadError as error:
            if error.partial:
                raise ValueError("Incomplete TLS record header") from None
            writer.write_eof()
            return records

        size = int.from_bytes(header[3:5], "big")
        if header[0] not in range(20, 25) or header[1] != 3 or size > MAX_RECORD:
            raise ValueError("Invalid TLS record header")
        try:
            payload = await reader.readexactly(size)
        except asyncio.IncompleteReadError:
            raise ValueError("Incomplete TLS record payload") from None

        writer.write(header + payload)
        await writer.drain()
        records += 1
        await asyncio.sleep(RECORD_DELAY)


async def bridge(client_reader, client_writer, apple_reader, apple_writer):
    """Run both directions; cancel the other pump if either one fails."""
    tasks = (
        asyncio.create_task(upload(client_reader, apple_writer)),
        asyncio.create_task(download(apple_reader, client_writer)),
    )
    try:
        _, records = await asyncio.gather(*tasks)
        return records
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


async def close(writer):
    writer.close()
    try:
        await asyncio.wait_for(writer.wait_closed(), 2)
    except (OSError, TimeoutError):
        writer.transport.abort()


async def serve():
    active = set()

    async def accept(client_reader, client_writer):
        if len(active) >= MAX_CONNECTIONS:
            await close(client_writer)
            return
        task = asyncio.current_task()
        active.add(task)
        apple_writer = None
        peer_port = client_writer.get_extra_info("peername")[1]
        try:
            client_writer.get_extra_info("socket").setsockopt(
                socket.IPPROTO_TCP, socket.TCP_NODELAY, 1
            )
            print(f"[{peer_port}] Connecting to {APPLE_CDN}", flush=True)
            apple_reader, apple_writer = await asyncio.wait_for(
                asyncio.open_connection(APPLE_CDN, PORT, family=socket.AF_INET),
                timeout=15,
            )
            apple_socket = apple_writer.get_extra_info("peername")
            print(f"[{peer_port}] Connected to {apple_socket[0]}", flush=True)
            records = await bridge(
                client_reader, client_writer, apple_reader, apple_writer
            )
            print(f"[{peer_port}] Closed; {records} TLS records forwarded", flush=True)
        except (OSError, TimeoutError, ValueError) as error:
            # Only connection errors, never request/response contents.
            print(f"[{peer_port}] {type(error).__name__}: {error}", flush=True)
        finally:
            try:
                if apple_writer is not None:
                    await close(apple_writer)
            finally:
                try:
                    await close(client_writer)
                finally:
                    active.discard(task)

    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
        # Windows: do not allow another process to reuse our listening address.
        if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        listener.bind((LISTEN_ADDRESS, PORT))
        server = await asyncio.start_server(accept, sock=listener)
        async with server:
            print(f"Listening on {LISTEN_ADDRESS}:{PORT} -> {APPLE_CDN}:{PORT}")
            print("Keep this window open until the iPhone/iPad has booted.")
            print("Press Ctrl+C to stop the relay.", flush=True)
            await server.serve_forever()


if __name__ == "__main__":
    try:
        asyncio.run(serve())
    except KeyboardInterrupt:
        print("Relay stopped.", flush=True)
    except OSError as error:
        raise SystemExit(f"Cannot start relay: {error}") from None
