# LKT — trade bot de limiteds da Roblox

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
Ou use a interface **LKT**: `python lkt.py`. Ela abre uma tela de login onde você cola o cookie, digitando de forma oculta ou pela área de transferência com `pkg install termux-api` e o app Termux:API. Depois vem um menu com estas opções:
- iniciar o bot;
- rodar um ciclo;
- ver estatísticas e histórico;
- analisar um item;
- gerar o dashboard;
- ligar e desligar opções nas configurações;
- rodar o probe;
- sair da conta.
Para manter o bot rodando com a tela apagada: `termux-wake-lock` antes do `run`.

**iPhone (a-Shell ou Pyto):** copie a pasta `trade_bot`, crie o `config.json` e rode `python3 bot.py once`.
O iOS suspende apps em segundo plano, então o modo `run` só funciona com o app aberto.

## Comandos
| comando | o que faz |
|---|---|
| `python bot.py run` | loop a cada `cycle_interval_s` |
| `python bot.py once` | um ciclo e depois as estatísticas |
| `python bot.py stats` / `stats 30` | estatísticas totais ou dos últimos 30 dias |
| `python bot.py history` / `history 50` | histórico das trades e compras concluídas |
| `python bot.py dashboard` | gera `data/dashboard.html` (o `run` também gera a cada ciclo); abra no navegador do celular |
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

## Anúncios no Rolimons (`trade_ads`)
O bot posta um anúncio de trade a cada `interval_min` minutos (padrão 20) pela API `api.rolimons.com/tradeads/v1/createad`.
Ele oferece os itens de `offer_item_ids` ou, se a lista estiver vazia, os 4 itens de maior valor do seu inventário, fora os que estão em `never_give`.
- `request_tags` aceita estes valores: any, demand, rares, robux, upgrade, downgrade, rap, wishlist, projecteds, adds.
- `roli_verification` é o cookie `_RoliVerification` do rolimons.com, que aparece depois que você verifica a sua conta lá.

Com `partners_from_rolimons_ads: true`, o bot também lê os anúncios recentes do Rolimons e coloca quem anunciou na lista de parceiros para receber ofertas.

## Sniper (`sniper`)
A cada `interval_s` segundos, o bot olha a revenda mais barata de cada item da `watchlist` (lista de assetIds). Ele só compra se todas estas condições valerem:
- o preço está pelo menos `min_discount` abaixo do valor real (padrão 20%);
- o item não é projetado, não está em queda e tem demanda maior ou igual a `min_demand`;
- o preço é menor ou igual a `max_price`;
- a compra cabe no limite de gasto de 24 horas (`daily_budget`).

`max_price` e `daily_budget` começam em 0, ou seja, o sniper não compra nada até você definir esses dois valores.

## Segurança das chaves
- `dry_run: true` (padrão): só registra no log o que faria. Desligue quando os logs fizerem sentido.
- `auto_accept`, `auto_decline` e `auto_send` ligam cada ação separadamente.
- `config.json` e `data/` estão no `.gitignore`. Nunca faça commit do cookie.
- `totp_secret` é opcional e é a chave base32 do seu app autenticador. Sem ela, quando a Roblox pedir 2FA numa trade, o bot só registra e você aprova manualmente.

## Arquivos
`bot.py` (loop e comandos), `rbx.py` (API da Roblox, CSRF, 429, 2FA), `market.py` (Rolimons e histórico, com cache),
`valuation.py` (lógica pura de avaliação), `stats.py` (estatísticas), `data/` (log, cache e estatísticas, criada quando o bot roda).
