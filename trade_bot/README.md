# KS NEXUS Trade Bot (limiteds da Roblox)

Bot de trade de limiteds que roda no celular. Ele avalia as trades recebidas, aceita ou recusa, envia ofertas,
evita itens projetados e guarda estatísticas. Usa só a biblioteca padrão do Python 3.8 ou mais novo, sem `pip install`.

## Instalação no celular

**Android (Termux, instalado pelo F-Droid):**
```sh
pkg install python git
git clone https://github.com/Lukepro2082/ksn-bear-boss
cd ksn-bear-boss/trade_bot
cp config.example.json config.json
nano config.json          # cole o cookie .ROBLOSECURITY
python bot.py probe       # confere se a API responde no formato esperado
python bot.py once        # um ciclo em dry_run (só registra decisões, não mexe em nada)
python bot.py run         # loop contínuo
```
Para manter o bot rodando com a tela apagada: `termux-wake-lock` antes do `run`.

**iPhone (a-Shell ou Pyto):** copie a pasta `trade_bot`, crie o `config.json` e rode `python3 bot.py once`.
O iOS suspende apps em segundo plano, então o modo `run` só funciona com o app aberto.

## Comandos
| comando | o que faz |
|---|---|
| `python bot.py run` | loop a cada `cycle_interval_s` |
| `python bot.py once` | um ciclo e depois as estatísticas |
| `python bot.py stats` / `stats 30` | estatísticas totais ou dos últimos 30 dias |
| `python bot.py check <assetId>` | analisa um item: valor, demanda, tendência e se é projetado (com o motivo) |
| `python bot.py probe` | mostra o JSON cru da API para conferir os formatos |

## Como ele decide
- **Valor base:** usa o valor do Rolimons. Se o item não tem valor no Rolimons, usa o RAP. Se o item é projetado, usa o preço de antes do pico.
- **Projetado:** o item é marcado como projetado se o Rolimons já marca, ou se o histórico de vendas da Roblox mostrar uma destas três coisas:
  RAP maior ou igual a `spike_ratio` vezes a linha de base dos últimos 14 a 90 dias,
  vendas recentes maiores ou iguais a `spike_ratio` vezes essa mesma base,
  ou alta de `long_growth_ratio` vezes ou mais em 3 a 6 meses.
  Exemplo: um item de RAP 200 vendido várias vezes por 5000 é marcado como projetado.
  O bot nunca aceita receber item projetado.
- **Aceite:** só fecha quando o que você recebe vale pelo menos `1 + min_margin` vezes o que você entrega
  (Robux recebido entra na conta com 30% a menos, por causa da taxa), e quando a soma ajustada por demanda, tendência e momentum também sai a seu favor.
  Recusa se o item recebido tiver demanda baixa, estiver em queda ou estiver em `never_give`.
- **Envio:** escolhe parceiros entre os IDs em `target_user_ids` e quem já te mandou trade. Lê o inventário tradável do parceiro,
  monta a melhor combinação de até 3x3 com lucro entre `min_margin` e `max_ask_margin` e confere o histórico dos itens pedidos antes de enviar.

## Segurança das chaves
- `dry_run: true` (padrão): só registra no log o que faria. Desligue quando os logs fizerem sentido.
- `auto_accept`, `auto_decline` e `auto_send` ligam cada ação separadamente.
- `config.json` e `data/` estão no `.gitignore`. Nunca faça commit do cookie.
- `totp_secret` é opcional e é a chave base32 do seu app autenticador. Sem ela, quando a Roblox pedir 2FA numa trade, o bot só registra e você aprova manualmente.

## Arquivos
`bot.py` (loop e comandos), `rbx.py` (API da Roblox, CSRF, 429, 2FA), `market.py` (Rolimons e histórico, com cache),
`valuation.py` (lógica pura de avaliação), `stats.py` (estatísticas), `data/` (log, cache e estatísticas, criada quando o bot roda).
