"""KSN Roblox Live Bridge: servidor MCP (stdio) + WebSocket local para o cliente Luau do executor.

O cliente (bridge/client.lua) roda dentro da partida pelo executor e se conecta em ws://127.0.0.1:PORTA.
As ferramentas MCP mandam comandos para ele e devolvem a resposta.

Tudo que vai para stdout e protocolo MCP; logs vao para stderr.
"""

from __future__ import annotations

import asyncio
import itertools
import json
import logging
import os
import sys
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from typing import Any, Literal

from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError
from websockets.asyncio.server import ServerConnection, serve
from websockets.exceptions import ConnectionClosed

HOST = "127.0.0.1"
PORT = int(os.environ.get("KSN_BRIDGE_PORT", "8765"))
MAX_MESSAGE_BYTES = 16 * 1024 * 1024
DECOMPILE_TIMEOUT = float(os.environ.get("KSN_BRIDGE_DECOMPILE_TIMEOUT", "120"))

log = logging.getLogger("ksn-bridge")
logging.basicConfig(stream=sys.stderr, level=logging.INFO, format="[ksn-bridge] %(message)s")


class BridgeError(ToolError):
    """Erro esperado (executor ausente, timeout, erro no Luau): a mensagem chega inteira ao modelo."""


class Bridge:
    """Um unico cliente de executor por vez; uma conexao nova substitui a antiga (script reexecutado)."""

    def __init__(self) -> None:
        self.conn: ServerConnection | None = None
        self.hello: dict[str, Any] | None = None
        self.pending: dict[int, asyncio.Future[dict[str, Any]]] = {}
        self.ids = itertools.count(1)

    def _fail_pending(self, reason: str) -> None:
        for fut in self.pending.values():
            if not fut.done():
                fut.set_exception(BridgeError(reason))
        self.pending.clear()

    async def handler(self, conn: ServerConnection) -> None:
        # Navegadores sempre mandam Origin; o WebSocket do executor nao. Isso impede que uma pagina web
        # aberta no PC se passe pelo executor na porta local.
        if conn.request is not None and conn.request.headers.get("Origin"):
            log.warning("conexao com Origin recusada: %s", conn.request.headers.get("Origin"))
            await conn.close(1008, "origin not allowed")
            return

        old = self.conn
        if old is not None:
            self._fail_pending("executor reconectou; comando anterior descartado")
            await old.close(1000, "replaced")
        self.conn, self.hello = conn, None
        log.info("executor conectado")

        try:
            async for raw in conn:
                try:
                    msg = json.loads(raw)
                except (json.JSONDecodeError, TypeError):
                    log.warning("mensagem invalida do executor ignorada")
                    continue
                if not isinstance(msg, dict):
                    continue
                if msg.get("type") == "hello":
                    self.hello = msg
                    log.info("hello: %s", json.dumps(msg, ensure_ascii=False))
                    continue
                fut = self.pending.pop(msg.get("id"), None)
                if fut is not None and not fut.done():
                    fut.set_result(msg)
        except ConnectionClosed:
            pass  # executor fechou o jogo ou caiu sem handshake de fechamento
        finally:
            if self.conn is conn:
                self.conn, self.hello = None, None
                self._fail_pending("executor desconectou")
                log.info("executor desconectado")

    async def call(self, op: str, args: dict[str, Any], timeout: float) -> dict[str, Any]:
        conn = self.conn
        if conn is None:
            raise BridgeError(
                "Executor nao conectado. Na partida, execute o client.lua da ponte "
                f"(ele conecta em ws://{HOST}:{PORT})."
            )
        req_id = next(self.ids)
        fut: asyncio.Future[dict[str, Any]] = asyncio.get_running_loop().create_future()
        self.pending[req_id] = fut
        try:
            await conn.send(json.dumps({"id": req_id, "op": op, "args": args}))
            msg = await asyncio.wait_for(fut, timeout)
        except TimeoutError:
            raise BridgeError(f"sem resposta do executor em {timeout:.0f}s (o codigo pode continuar rodando)") from None
        finally:
            self.pending.pop(req_id, None)
        if not msg.get("ok"):
            raise BridgeError(str(msg.get("error") or "erro desconhecido no executor"))
        return msg


bridge = Bridge()


@asynccontextmanager
async def lifespan(_server: MCPServer) -> AsyncIterator[None]:
    # ping_interval=None: nem todo WebSocket de executor responde ping, e um ping sem resposta derrubaria a ponte.
    async with serve(bridge.handler, HOST, PORT, max_size=MAX_MESSAGE_BYTES, ping_interval=None):
        log.info("esperando executor em ws://%s:%d", HOST, PORT)
        yield


mcp = MCPServer(
    name="ksn-roblox-bridge",
    instructions=(
        "Ponte ao vivo para um cliente Roblox com executor. Os caminhos de instancia usam o formato de "
        "GetFullName (ex.: 'Workspace.Map.SamBoss'; 'game' e a raiz). Comece com bridge_status. "
        "run_luau roda codigo arbitrario no cliente e devolve print/warn e os valores retornados."
    ),
    lifespan=lifespan,
)


def _dump(obj: Any) -> str:
    return json.dumps(obj, ensure_ascii=False, indent=1)


@mcp.tool()
async def bridge_status() -> str:
    """Mostra se o executor esta conectado e os dados da partida (PlaceId, JobId, jogador, executor)."""
    if bridge.conn is None:
        return f"Executor nao conectado. Esperando em ws://{HOST}:{PORT}."
    msg = await bridge.call("ping", {}, timeout=10)
    return _dump({"connected": True, "hello": bridge.hello, "live": msg.get("result")})


@mcp.tool()
async def run_luau(code: str, timeout_s: float = 15) -> str:
    """Roda codigo Luau no cliente (contexto do executor). print/warn sao capturados; os valores
    retornados com `return` sao serializados. Helpers disponiveis no codigo: `resolve(path)` e `ser(value)`."""
    msg = await bridge.call("exec", {"code": code}, timeout=max(1.0, min(timeout_s, 300.0)))
    return _dump({"logs": msg.get("logs", []), "returns": msg.get("result")})


@mcp.tool()
async def get_tree(path: str = "game", depth: int = 2, max_children: int = 200) -> str:
    """Arvore de instancias a partir de `path` (nome, classe, filhos). depth 1-6."""
    msg = await bridge.call(
        "tree", {"path": path, "depth": max(1, min(depth, 6)), "maxChildren": max(1, min(max_children, 2000))}, 30
    )
    return _dump(msg.get("result"))


@mcp.tool()
async def get_properties(path: str, extra: list[str] | None = None) -> str:
    """Propriedades comuns da instancia (posicao, anchored, vida, valor, texto...), atributos e tags.
    `extra` adiciona nomes de propriedades para tentar ler."""
    msg = await bridge.call("props", {"path": path, "extra": extra or []}, 15)
    return _dump(msg.get("result"))


@mcp.tool()
async def find_instances(root: str = "game", name: str = "", class_name: str = "", limit: int = 200) -> str:
    """Busca descendentes de `root` cujo nome contem `name` (sem diferenciar maiusculas) e/ou que
    sejam da classe `class_name` (IsA)."""
    msg = await bridge.call(
        "find", {"root": root, "name": name, "className": class_name, "limit": max(1, min(limit, 5000))}, 60
    )
    return _dump(msg.get("result"))


@mcp.tool()
async def decompile_script(path: str) -> str:
    """Codigo decompilado de um LocalScript/ModuleScript (precisa de `decompile` no executor)."""
    msg = await bridge.call("decompile", {"path": path}, DECOMPILE_TIMEOUT)
    result = msg.get("result")
    return result if isinstance(result, str) else _dump(result)


@mcp.tool()
async def list_remotes(root: str = "game", limit: int = 1000) -> str:
    """Lista RemoteEvent, UnreliableRemoteEvent e RemoteFunction abaixo de `root`."""
    msg = await bridge.call("remotes", {"root": root, "limit": max(1, min(limit, 5000))}, 60)
    return _dump(msg.get("result"))


@mcp.tool()
async def remote_log(action: Literal["start", "stop", "read", "clear"] = "read", since: int = 0) -> str:
    """Logger de FireServer/InvokeServer feitos pelo jogo. start/stop liga e desliga; read devolve as
    entradas com indice > `since` (use o `last` da leitura anterior); clear apaga o buffer."""
    msg = await bridge.call("remotelog", {"action": action, "since": since}, 15)
    return _dump(msg.get("result"))


if __name__ == "__main__":
    mcp.run("stdio")
