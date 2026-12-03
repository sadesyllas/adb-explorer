"""Inject a single publication-time fault into an owned M5 trial on port 15539."""

import asyncio
import re
import sys
from pathlib import Path


COMMAND = b'/system/bin/unzip -n /proc/self/fd/0 "$pattern" <&3 2>&1'


async def forward(source, destination):
    while chunk := await source.read(65536):
        destination.write(chunk)
        await destination.drain()


async def frame(reader):
    return await reader.readexactly(int(await reader.readexactly(4), 16))


async def send(writer, request):
    writer.write(f"{len(request):04x}".encode() + request)
    await writer.drain()


def fault(request):
    if not request.startswith(b"shell,v2,raw:") or scope not in request:
        return request
    if mode == "race" and COMMAND in request:
        marker.write_text("inserted competing creation after vacancy check\n")
        # A subshell uses the same pinned fixture directory but has no access to the stage.
        competitor = b"""(set -C; printf '%s' 'independent fixture competitor' > "$target") || exit 1\n"""
        return request.replace(COMMAND, competitor + COMMAND, 1)
    if mode == "interrupt" and COMMAND in request:
        marker.write_text("started the real ziptool with a scoped interruption watch\n")
        # Only the process created by this command can receive a signal. Once
        # real output is visible, stop it before returning its failed status.
        stop = b"""(
""" + COMMAND + b""" &
extractor=$!
while [ ! -s "$target" ]; do
    kill -0 "$extractor" 2>/dev/null || break
done
if [ -s "$target" ] && kill -STOP "$extractor" 2>/dev/null; then
    printf 'interrupted real extractor with a nonempty destination\\n' >&2
    kill -KILL "$extractor" 2>/dev/null
fi
wait "$extractor"
) 2>&1"""
        return request.replace(COMMAND, stop, 1)
    if mode == "unsupported" and b"method=unsupported" in request:
        old = b"""printf '%s\n%s\n%s\n%s' "$parent_id" "$stage_id" "$prior" "$method" """
        old = old.rstrip()
        if old in request:
            marker.write_text("forced the discovery reply for a destination lacking safe primitives\n")
            return request.replace(old, b"method=unsupported\n" + old, 1)
    return request


async def proxy(client, client_writer):
    phone, phone_writer = await asyncio.open_connection("127.0.0.1", port)
    try:
        request = await frame(client)
        await send(phone_writer, request)
        if request.startswith(b"host:transport-id:"):
            status = await phone.readexactly(4)
            client_writer.write(status)
            await client_writer.drain()
            if status == b"OKAY":
                await send(phone_writer, fault(await frame(client)))
        tasks = [asyncio.create_task(forward(client, phone_writer)), asyncio.create_task(forward(phone, client_writer))]
        _, pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for task in pending:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
    except asyncio.IncompleteReadError:
        pass
    finally:
        phone_writer.close()
        client_writer.close()


async def main():
    async with await asyncio.start_server(proxy, "127.0.0.1", 15539) as server:
        await server.serve_forever()


port = int(sys.argv[1])
scope = sys.argv[2].encode()
marker = Path(sys.argv[3])
mode = sys.argv[4]
if not re.fullmatch(rb"/storage/emulated/0/Download/ADBExplorer-M5-[A-F0-9-]{36}/\.m5-controlled", scope):
    raise SystemExit("Use an owned, UUID-named M5 fixture.")
if mode not in {"race", "interrupt", "unsupported"}:
    raise SystemExit("Choose race, interrupt, or unsupported.")
asyncio.run(main())
