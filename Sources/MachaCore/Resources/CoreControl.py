import asyncio
import errno
import importlib.metadata
import json
import sys

import aiohttp
from aiohttp.client_exceptions import UnixClientConnectorError

sys.path.append("/usr/src/homeassistant")
from homeassistant.const import __version__


SOCKET = "/tmp/macha-core.sock"
MAX_REQUEST_SIZE = 64 * 1024


async def wait_running(websocket):
    command_id = 0
    while True:
        command_id += 1
        await websocket.send_json({"id": command_id, "type": "get_config"})
        result = await websocket.receive_json()
        if result.get("id") != command_id or not result.get("success"):
            raise RuntimeError("Core rejected get_config")
        if result["result"]["state"] == "RUNNING":
            return
        await asyncio.sleep(1)


async def initialize_backup(websocket):
    command_id = 0

    async def command(kind, **values):
        nonlocal command_id
        command_id += 1
        await websocket.send_json({"id": command_id, "type": kind, **values})
        result = await websocket.receive_json()
        if result.get("id") != command_id or not result.get("success"):
            raise RuntimeError(f"Core rejected {kind}")
        return result["result"]

    while True:
        config = await command("get_config")
        if config["state"] == "RUNNING":
            break
        await asyncio.sleep(1)
    while True:
        agents = await command("backup/agents/info")
        if any(agent["agent_id"] == "hassio.local" for agent in agents["agents"]):
            break
        await asyncio.sleep(1)
    config = (await command("backup/config/info"))["config"]
    selected = config["create_backup"]["agent_ids"]
    if selected == ["hassio.local"]:
        return
    if selected:
        raise RuntimeError("Backup selection was already configured")
    await command("backup/config/update", create_backup={"agent_ids": ["hassio.local"]})
    config = (await command("backup/config/info"))["config"]
    if config["create_backup"]["agent_ids"] != ["hassio.local"]:
        raise RuntimeError("Backup selection was not initialized")


async def execute(request):
    connector = aiohttp.UnixConnector(path=SOCKET)
    async with aiohttp.ClientSession(connector=connector) as session:
        async with asyncio.timeout(180 if request["operation"] in ("initialize_backup", "wait_running") else 60):
            while True:
                try:
                    websocket = await session.ws_connect("http://localhost/api/websocket")
                    break
                except UnixClientConnectorError as error:
                    if (request["operation"] not in ("initialize_backup", "wait_running")
                            or error.os_error.errno not in (errno.ENOENT, errno.ECONNREFUSED)):
                        raise
                    await asyncio.sleep(1)
            async with websocket:
                greeting = await websocket.receive_json()
                if greeting.get("type") != "auth_ok":
                    raise RuntimeError("Core Supervisor socket authentication failed")
                operation = request["operation"]
                if operation == "initialize_backup":
                    await initialize_backup(websocket)
                    return
                if operation == "wait_running":
                    await wait_running(websocket)
                    return
                if operation == "event":
                    command = {"id": 1, "type": "supervisor/event", "data": request["data"]}
                elif operation == "ingress_user":
                    command = {"id": 1, "type": "config/auth/list"}
                else:
                    command = {"id": 1, "type": "backup/" + operation}
                await websocket.send_json(command)
                result = await websocket.receive_json()
                if result.get("id") != 1 or result.get("success") is not True:
                    raise RuntimeError("Core rejected the Supervisor command")
                if operation == "ingress_user":
                    users = result.get("result")
                    if not isinstance(users, list):
                        raise RuntimeError("Core returned invalid users")
                    user = next((item for item in users if item.get("id") == request["user_id"]), None)
                    if user is None:
                        return None
                    return {key: user.get(key) for key in ("id", "name", "username", "group_ids", "is_active")}


def main():
    if (__version__ != "2026.12.2"
            or importlib.metadata.version("aiohasupervisor") != "0.11.0"):
        raise RuntimeError("Unsupported Home Assistant Supervisor contract")
    raw = sys.stdin.buffer.read(MAX_REQUEST_SIZE + 1)
    if len(raw) > MAX_REQUEST_SIZE:
        raise ValueError("Core command exceeds the maximum size")
    request = json.loads(raw)
    if not isinstance(request, dict):
        raise ValueError("Invalid Core command")
    if request.get("operation") in ("start", "end", "initialize_backup", "wait_running"):
        valid = set(request) == {"operation"}
    elif request.get("operation") == "event":
        valid = set(request) == {"operation", "data"} and isinstance(request["data"], dict)
    elif request.get("operation") == "ingress_user":
        valid = (set(request) == {"operation", "user_id"} and isinstance(request["user_id"], str)
                 and 0 < len(request["user_id"]) <= 128)
    else:
        valid = False
    if not valid:
        raise ValueError("Invalid Core command")
    result = asyncio.run(execute(request))
    print(json.dumps({"user": result} if request["operation"] == "ingress_user" else {"ok": True}), flush=True)


if __name__ == "__main__":
    main()
