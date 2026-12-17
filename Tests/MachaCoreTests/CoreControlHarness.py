import asyncio
import runpy
import sys
import types


aiohttp = types.ModuleType("aiohttp")
exceptions = types.ModuleType("aiohttp.client_exceptions")
exceptions.UnixClientConnectorError = type("UnixClientConnectorError", (Exception,), {})
sys.modules["aiohttp"] = aiohttp
sys.modules["aiohttp.client_exceptions"] = exceptions
homeassistant = types.ModuleType("homeassistant")
constants = types.ModuleType("homeassistant.const")
constants.__version__ = "2026.12.2"
sys.modules["homeassistant"] = homeassistant
sys.modules["homeassistant.const"] = constants
module = runpy.run_path(sys.argv[1])


class WebSocket:
    def __init__(self, selection):
        self.selection = selection
        self.requests = []

    async def send_json(self, request):
        self.requests.append(request)
        if request["type"] == "backup/config/update":
            self.selection = request["create_backup"]["agent_ids"]

    async def receive_json(self):
        request = self.requests[-1]
        kind = request["type"]
        if kind == "get_config":
            result = {"state": "RUNNING"}
        elif kind == "backup/agents/info":
            result = {"agents": [{"agent_id": "hassio.local"}]}
        elif kind == "backup/config/info":
            result = {"config": {"create_backup": {"agent_ids": self.selection}}}
        else:
            result = None
        return {"id": request["id"], "success": True, "result": result}


async def check():
    ready = WebSocket([])
    await module["wait_running"](ready)
    assert [item["type"] for item in ready.requests] == ["get_config"]
    fresh = WebSocket([])
    await module["initialize_backup"](fresh)
    assert fresh.selection == ["hassio.local"]
    assert [item["id"] for item in fresh.requests] == list(range(1, 6))
    existing = WebSocket(["hassio.local"])
    await module["initialize_backup"](existing)
    assert all(item["type"] != "backup/config/update" for item in existing.requests)
    configured = WebSocket(["other.agent"])
    try:
        await module["initialize_backup"](configured)
    except RuntimeError:
        pass
    else:
        raise AssertionError("Existing backup selection was overwritten")
    assert configured.selection == ["other.agent"]


asyncio.run(check())
