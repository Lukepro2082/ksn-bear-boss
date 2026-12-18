# KSN Roblox Live Bridge

Servidor MCP que deixa o Claude inspecionar e testar a partida ao vivo pelo seu executor,
como se fosse o Studio: árvore de instâncias, propriedades, busca, decompile, remotes e código Luau.

```
Claude (Desktop / Code)  --stdio MCP-->  server.py  --ws://127.0.0.1:8765-->  client.lua (executor, na partida)
```

O servidor só escuta em `127.0.0.1` e recusa conexões de navegador (cabeçalho `Origin`).

## Instalação (Windows)

1. Python 3.11 ou mais novo (testado com 3.13).
2. Baixe esta pasta `bridge` e instale as dependências:
   ```
   py -m pip install -r requirements.txt
   ```
3. Registre o servidor no Claude:
   - **Claude Code:** `claude mcp add ksn-roblox -- py C:\CAMINHO\bridge\server.py`
   - **Claude Desktop:** em `%APPDATA%\Claude\claude_desktop_config.json`:
     ```json
     { "mcpServers": { "ksn-roblox": { "command": "py", "args": ["C:\\CAMINHO\\bridge\\server.py"] } } }
     ```
     e reinicie o Claude Desktop.
4. Na partida, rode no executor:
   ```lua
   loadstring(game:HttpGet("https://raw.githubusercontent.com/Lukepro2082/ksn-bear-boss/main/bridge/client.lua"))()
   ```
   O cliente tenta reconectar a cada 3 s, então tanto faz qual dos dois abre primeiro.
   Para parar: `getgenv().__KSN_BRIDGE.stop()`.

Porta diferente: variável de ambiente `KSN_BRIDGE_PORT` no servidor e `getgenv().KSN_BRIDGE_PORT = <porta>`
antes do `loadstring`.

## Ferramentas

| Ferramenta | O que faz |
|---|---|
| `bridge_status` | Conectado? PlaceId, JobId, jogador, executor e o que ele suporta. |
| `get_tree` | Árvore de instâncias a partir de um caminho (`Workspace.Map.SamBoss`). |
| `get_properties` | Propriedades comuns, atributos, tags e se você é dono da física da peça. |
| `find_instances` | Busca por nome e/ou classe. |
| `list_remotes` | Todos os RemoteEvent/RemoteFunction. |
| `decompile_script` | Código de LocalScript/ModuleScript (precisa de `decompile`). |
| `remote_log` | Liga, desliga e lê o log de FireServer/InvokeServer do jogo. |
| `run_luau` | Roda Luau na partida e devolve `print`/`warn` e os valores do `return`. |

Requisitos do executor: `WebSocket.connect` (obrigatório); `decompile`, `hookmetamethod`, `setfenv` e
`isnetworkowner` habilitam as ferramentas correspondentes.
