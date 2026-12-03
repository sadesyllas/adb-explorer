import asyncio
import sys
from pathlib import Path


async def service(reader, writer):
    length = await reader.readexactly(4)
    request = await reader.readexactly(int(length, 16))
    writer.write(length + request)
    await writer.drain()
    return request


async def relay(reader, writer):
    while chunk := await reader.read(65536):
        writer.write(chunk)
        await writer.drain()


async def proxy(client, client_writer):
    phone, phone_writer = await asyncio.open_connection("127.0.0.1", port)
    try:
        request = await service(client, phone_writer)
        if request.startswith(b"host:transport-id:"):
            status = await phone.readexactly(4)
            client_writer.write(status)
            await client_writer.drain()
            if status == b"OKAY":
                request = await service(client, phone_writer)
        # Forward the destination stat and drop only the successful terminal
        # shell exit for the chosen fixture's replacement command.
        if request.startswith(b"shell,v2,raw:") and target in request and (
            b'mv -f -- "$source" .' in request or b"/system/bin/unzip -n /proc/self/fd/0" in request
        ):
            status = await phone.readexactly(4)
            if status != b"OKAY":
                raise RuntimeError(f"ADB failed to open the scoped publication shell: {status!r}")
            client_writer.write(status)
            await client_writer.drain()
            while True:
                header = await phone.readexactly(5)
                body = await phone.readexactly(int.from_bytes(header[1:], "little"))
                if header[0] == 3:
                    if body != b"\0":
                        raise RuntimeError(f"Phone publication was unsuccessful: {body!r}")
                    observed.write_text("ADB shell returned successful publication and destination stat\n")
                    return
                client_writer.write(header + body)
                await client_writer.drain()
        else:
            relays = [asyncio.create_task(relay(client, phone_writer)), asyncio.create_task(relay(phone, client_writer))]
            _, pending = await asyncio.wait(relays, return_when=asyncio.FIRST_COMPLETED)
            for task in pending:
                task.cancel()
            await asyncio.gather(*relays, return_exceptions=True)
    finally:
        phone_writer.close()
        client_writer.close()


async def main():
    async with await asyncio.start_server(proxy, "127.0.0.1", 15538) as server:
        await server.serve_forever()


port = int(sys.argv[1])
target = sys.argv[2].encode()
observed = Path(sys.argv[3])
asyncio.run(main())
