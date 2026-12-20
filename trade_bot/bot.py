"""KS NEXUS trade bot para limiteds da Roblox. Roda no celular (Termux/a-Shell/Pydroid).

Uso:
  python bot.py run            loop continuo (Ctrl+C para parar)
  python bot.py once           um ciclo so
  python bot.py stats [dias]   estatisticas (ex: python bot.py stats 30)
  python bot.py history [n]    historico das ultimas n trades/compras
  python bot.py dashboard      gera data/dashboard.html (abra no navegador do celular)
  python bot.py check ID       analisa um item (projetado? momentum?)
  python bot.py probe          mostra respostas cruas da API para conferir formatos
"""
from __future__ import annotations

import json
import os
import sys
import time
from datetime import datetime

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from market import Market, _load  # noqa: E402
from rbx import ChallengeRequired, Roblox, RobloxError  # noqa: E402
from stats import Stats  # noqa: E402
from valuation import (DEMAND_NAMES, TREND_NAMES, Holding, build_offer, evaluate_trade,  # noqa: E402
                       safe_value, snipe_decision)

DATA = os.path.join(HERE, "data")
DASHBOARD = os.path.join(DATA, "dashboard.html")
LOG_PATH = os.path.join(DATA, "bot.log")


def log(msg: str) -> None:
    line = f"{datetime.now().strftime('%H:%M:%S')} {msg}"
    print(line, flush=True)
    with open(LOG_PATH, "a", encoding="utf-8") as f:
        f.write(line + "\n")


def load_config() -> dict:
    path = os.path.join(HERE, "config.json")
    if not os.path.exists(path):
        sys.exit("Falta config.json: copie config.example.json para config.json e preencha o cookie.")
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def names(hs: list[Holding]) -> str:
    return ", ".join(f"{h.item.name}({safe_value(h.item):.0f})" for h in hs) or "-"


class Bot:
    def __init__(self, cfg: dict):
        os.makedirs(DATA, exist_ok=True)
        self.cfg = cfg
        self.dry = bool(cfg.get("dry_run", True))
        self.rbx = Roblox(cfg["cookie"], cfg.get("totp_secret", ""), float(cfg.get("min_request_interval_s", 1.2)), log)
        self.market = Market(self.rbx, cfg, DATA, log)
        self.stats = Stats(os.path.join(DATA, "stats.json"))
        self.partners: dict[str, float] = {str(u): 0.0 for u in cfg.get("target_user_ids", [])}
        self.partners.update(self.stats.s.setdefault("partners", {}))
        self._dry_tried: set[str] = set()
        self._skipped: set[str] = set()  # avaliadas nesta execucao sem acao (dry/manual)

    def start(self) -> None:
        uid, name = self.rbx.login()
        log(f"logado como {name} ({uid}) | dry_run={self.dry}")

    # ---------- ciclo ----------
    def cycle(self) -> None:
        self.market.refresh_values()
        mine = self.market.holdings_from_entries(self.rbx.tradable_items(self.rbx.user_id), with_history=False)
        rap = sum(h.item.rap for h in mine)
        val = sum(int(h.item.value if h.item.value > 0 else h.item.rap) for h in mine)
        self.stats.snapshot(rap, val, len(mine))
        log(f"inventario: {len(mine)} itens | RAP {rap:,} | valor {val:,}")
        self.handle_inbound()
        self.check_outbound()
        if self.cfg.get("partners_from_rolimons_ads", True):
            self.pull_ad_partners()
        if self.cfg.get("auto_send", False):
            self.send_offers(mine)
        if self.cfg.get("trade_ads", {}).get("enabled", False):
            self.post_ad(mine)
        if self.cfg.get("sniper", {}).get("enabled", False):
            self.snipe()
        self.stats.s["partners"] = self.partners
        self.stats.save()
        self.stats.dashboard(DASHBOARD)

    def _split(self, d: dict) -> tuple[list[dict], int, list[dict], int, int]:
        """Devolve (meus itens, meu robux, itens dele, robux dele, id dele) de um trade v2."""
        a, b = d.get("participantAOffer") or {}, d.get("participantBOffer") or {}
        me, them = (a, b) if int((a.get("user") or {}).get("id", 0)) == self.rbx.user_id else (b, a)
        return (me.get("items") or [], int(me.get("robux") or 0), them.get("items") or [],
                int(them.get("robux") or 0), int((them.get("user") or {}).get("id", 0)))

    def handle_inbound(self) -> None:
        handled = self.stats.s["handled"]
        for row in self.rbx.trade_list("Inbound"):
            tid = str(row["id"])
            if tid in self._skipped:
                continue
            if tid in handled:
                continue
            seen = self.stats.s.setdefault("seen", {})
            if tid not in seen:
                seen[tid] = time.time()
                self.stats.inc("inbound_seen")
            d = self.rbx.trade_details(int(tid))
            my_items, my_rbx, their_items, their_rbx, their_id = self._split(d)
            give = self.market.holdings_from_entries(my_items, with_history=False)
            recv = self.market.holdings_from_entries(their_items, with_history=True)
            if len(give) != len(my_items) or len(recv) != len(their_items):
                log(f"[in {tid}] formato de item inesperado, ignorando. Rode 'probe'.")
                handled[tid] = "parse_error"
                self.stats.inc("inbound_ignored")
                continue
            v = evaluate_trade(give, my_rbx, recv, their_rbx, self.cfg)
            log(f"[in {tid}] de {their_id}: dou [{names(give)}]+{my_rbx}R$ recebo [{names(recv)}]+{their_rbx}R$ "
                f"-> {'ACEITAR' if v.accept else 'RECUSAR'}: {'; '.join(v.reasons)}")
            if their_id:
                self.partners.setdefault(str(their_id), 0.0)
            action = "accept" if v.accept else "decline"
            if (action == "accept" and not self.cfg.get("auto_accept", False)) or \
               (action == "decline" and not self.cfg.get("auto_decline", False)) or self.dry:
                self._skipped.add(tid)  # nao marca como tratada: reavalia quando ligar o modo real
                continue
            try:
                if action == "accept":
                    self.rbx.accept(int(tid))
                    self.stats.inc("inbound_accepted")
                    self.stats.record_trade(tid, v.give_value, v.recv_value, "inbound", names(give), names(recv))
                else:
                    self.rbx.decline(int(tid))
                    self.stats.inc("inbound_declined")
                handled[tid] = action
            except ChallengeRequired as e:
                self.stats.inc("challenges")
                log(f"[in {tid}] {e}")
            except RobloxError as e:
                log(f"[in {tid}] falhou: {e}")
                handled[tid] = f"error_{action}"

    def check_outbound(self) -> None:
        sent = self.stats.s["sent"]
        open_ids = [k for k, v in sent.items() if v.get("state") == "open"]
        if not open_ids:
            return
        done = {str(r["id"]) for r in self.rbx.trade_list("Completed", 100)}
        dead = {str(r["id"]) for r in self.rbx.trade_list("Inactive", 100)}
        for k in open_ids:
            if k in done:
                sent[k]["state"] = "completed"
                self.stats.inc("outbound_completed")
                self.stats.record_trade(k, sent[k]["give"], sent[k]["recv"], "outbound",
                                        sent[k].get("give_names", ""), sent[k].get("recv_names", ""))
                log(f"[out {k}] FECHOU: lucro {sent[k]['recv'] - sent[k]['give']:+.0f}")
            elif k in dead:
                sent[k]["state"] = "inactive"
                self.stats.inc("outbound_declined")

    def send_offers(self, mine: list[Holding]) -> None:
        sent = self.stats.s["sent"]
        hour_ago = time.time() - 3600
        budget = int(self.cfg.get("max_sends_per_hour", 6)) - sum(1 for v in sent.values() if v["t"] >= hour_ago)
        cooldown = float(self.cfg.get("partner_cooldown_h", 24)) * 3600
        for uid in sorted(self.partners, key=lambda u: self.partners[u]):
            if budget <= 0:
                break
            if time.time() - self.partners[uid] < cooldown or int(uid) == self.rbx.user_id or uid in self._dry_tried:
                continue
            if self.dry:
                self._dry_tried.add(uid)  # em dry_run nao gasta o cooldown salvo do parceiro
            else:
                self.partners[uid] = time.time()
            if not self.rbx.can_trade_with(int(uid)):
                continue
            theirs = self.market.holdings_from_entries(self.rbx.tradable_items(int(uid), 3), with_history=False)
            excluded: set[int] = set()
            for _ in range(3):
                pool = [h for h in theirs if h.item.asset_id not in excluded]
                found = build_offer(mine, pool, self.cfg)
                if not found:
                    break
                give, recv, _v = found
                # confere historico (projecao) so dos itens escolhidos, que e caro
                for h in recv:
                    h.item = self.market.info(h.item.asset_id, with_history=True)
                v = evaluate_trade(give, 0, recv, 0, self.cfg)
                if not v.accept:
                    excluded |= {h.item.asset_id for h in recv if h.item.is_projected} or {recv[0].item.asset_id}
                    continue
                log(f"[out] para {uid}: dou [{names(give)}] recebo [{names(recv)}] {'; '.join(v.reasons)}")
                if self.dry:
                    budget -= 1
                    break
                try:
                    tid = self.rbx.send_trade(int(uid), [h.instance_id for h in give], [h.instance_id for h in recv])
                    sent[str(tid)] = {"t": time.time(), "user": uid, "give": v.give_value,
                                      "recv": v.recv_value, "state": "open",
                                      "give_names": names(give), "recv_names": names(recv)}
                    self.stats.inc("sent")
                    budget -= 1
                    log(f"[out] enviada trade {tid}")
                except ChallengeRequired as e:
                    self.stats.inc("challenges")
                    log(f"[out] {e}")
                    return
                except RobloxError as e:
                    self.stats.inc("send_failed")
                    log(f"[out] falhou: {e}")
                break

    # ---------- parceiros pelos anuncios do Rolimons ----------
    def pull_ad_partners(self) -> None:
        st = self.stats.s.setdefault("timers", {})
        if time.time() - st.get("ads_pull", 0) < 300:
            return
        st["ads_pull"] = time.time()
        try:
            ids = self.market.recent_ad_user_ids()
        except (OSError, ValueError) as e:
            log(f"[ads] leitura falhou: {e}")
            return
        new = [u for u in ids if str(u) not in self.partners]
        for u in new:
            self.partners[str(u)] = 0.0
        if len(self.partners) > 2000:  # mantem os mais recentes
            for k in sorted(self.partners, key=lambda k: self.partners[k])[:len(self.partners) - 2000]:
                if k not in map(str, self.cfg.get("target_user_ids", [])):
                    self.partners.pop(k, None)
        if new:
            log(f"[ads] +{len(new)} parceiros ativos vindos do Rolimons")

    # ---------- anuncio automatico no Rolimons ----------
    def post_ad(self, mine: list[Holding]) -> None:
        ac = self.cfg["trade_ads"]
        st = self.stats.s.setdefault("timers", {})
        if time.time() - st.get("ad_post", 0) < float(ac.get("interval_min", 20)) * 60:
            return
        token = ac.get("roli_verification", "")
        if not token:
            log("[ad] trade_ads.roli_verification vazio; anuncio desligado")
            return
        offer = ac.get("offer_item_ids") or [h.item.asset_id for h in sorted(
            (h for h in mine if not h.on_hold and str(h.item.asset_id) not in map(str, self.cfg.get("never_give", []))),
            key=lambda h: -safe_value(h.item))[:4]]
        offer = list(dict.fromkeys(int(x) for x in offer))[:4]
        if not offer:
            return
        st["ad_post"] = time.time()
        req, tags = [int(x) for x in ac.get("request_item_ids", [])], ac.get("request_tags", ["any", "upgrade"])
        if self.dry:
            log(f"[ad] (dry) anunciaria {offer} pedindo {req} {tags}")
            return
        ok, info = self.market.post_trade_ad(token, self.rbx.user_id, offer, req, tags)
        log(f"[ad] {'postado' if ok else 'falhou'}: {info}")
        if ok:
            self.stats.inc("ads_posted")

    # ---------- sniper de revendas abaixo do valor ----------
    def snipe(self) -> None:
        sc = self.cfg["sniper"]
        st = self.stats.s.setdefault("timers", {})
        spent = self.stats.s.setdefault("snipe_spent", [])
        day_ago = time.time() - 86400
        spent[:] = [x for x in spent if x[0] >= day_ago]
        budget = int(sc.get("daily_budget", 0)) - sum(x[1] for x in spent)
        if budget <= 0 or time.time() - st.get("snipe", 0) < float(sc.get("interval_s", 60)):
            return
        st["snipe"] = time.time()
        rules = {**self.cfg, **{f"snipe_{k}": v for k, v in sc.items()}}
        for aid in [int(x) for x in sc.get("watchlist", [])]:
            it = self.market.info(aid, with_history=True)
            cid = self.market.collectible_id(aid)
            if not cid:
                continue
            for lst in self.rbx.resellers(cid, 3):
                price = int(lst.get("price") or 0)
                ok, why = snipe_decision(it, price, rules)
                if not ok or price > budget:
                    break  # lista vem do mais barato; se o mais barato nao serve, os outros tambem nao
                log(f"[snipe] {it.name}: {why}")
                if self.dry:
                    break
                try:
                    r = self.rbx.purchase_resale(cid, lst)
                except (RobloxError, ChallengeRequired, KeyError) as e:
                    self.stats.inc("snipe_failed")
                    log(f"[snipe] falhou: {e}")
                    break
                if r.get("purchased"):
                    self.stats.inc("snipes")
                    spent.append([time.time(), price])
                    budget -= price
                    self.stats.record_trade(f"snipe-{lst.get('collectibleItemInstanceId')}", price,
                                            safe_value(it), "snipe", f"{price} R$", it.name)
                else:
                    self.stats.inc("snipe_failed")
                    log(f"[snipe] nao comprou: {r}")
                break


def cmd_check(bot: Bot, asset_id: int) -> None:
    bot.market.refresh_values()
    it = bot.market.info(asset_id)
    p = it.projection
    print(f"{it.name} ({asset_id})\n RAP {it.rap} | valor {it.value} | demanda {DEMAND_NAMES.get(it.demand)} | "
          f"tendencia {TREND_NAMES.get(it.trend)} | projetado(Rolimons) {it.rolimons_projected} | hyped {it.hyped}")
    if p:
        print(f" base {p.baseline} | recente {p.recent} | momentum {p.momentum} | historico ok {p.has_history}")
        print(f" PROJETADO: {it.is_projected} {p.reasons}")


def cmd_probe(bot: Bot) -> None:
    def show(title, fn):
        try:
            print(f"--- {title}\n{json.dumps(fn(), indent=1)[:2500]}")
        except Exception as e:  # noqa: BLE001 - diagnostico, mostra qualquer falha
            print(f"--- {title}: ERRO {e}")
    show("tradableItems (meu)", lambda: bot.rbx.get(
        f"https://trades.roblox.com/v2/users/{bot.rbx.user_id}/tradableItems?sortBy=CreationTime&sortOrder=Desc&limit=10"))
    show("Inbound", lambda: bot.rbx.trade_list("Inbound", 10))
    rows = bot.rbx.trade_list("Inbound", 10)
    if rows:
        show("v2 trade details", lambda: bot.rbx.trade_details(rows[0]["id"]))


def main() -> None:
    cmd = sys.argv[1] if len(sys.argv) > 1 else "run"
    os.makedirs(DATA, exist_ok=True)
    if cmd in ("stats", "history", "dashboard"):
        st = Stats(os.path.join(DATA, "stats.json"))
        if cmd == "stats":
            print(st.report(float(sys.argv[2]) if len(sys.argv) > 2 else None))
        elif cmd == "history":
            print(st.history(int(sys.argv[2]) if len(sys.argv) > 2 else 30))
        else:
            st.dashboard(DASHBOARD)
            print(f"gerado: {DASHBOARD}")
        return
    cfg = load_config()
    bot = Bot(cfg)
    bot.start()
    if cmd == "check":
        cmd_check(bot, int(sys.argv[2]))
    elif cmd == "probe":
        cmd_probe(bot)
    elif cmd == "once":
        bot.cycle()
        print(bot.stats.report())
    elif cmd == "run":
        interval = float(cfg.get("cycle_interval_s", 120))
        while True:
            try:
                bot.cycle()
            except (RobloxError, RuntimeError, OSError, ValueError, KeyError) as e:
                log(f"[ciclo] erro: {e}")
            time.sleep(interval)
    else:
        print(__doc__)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\nparado.")
