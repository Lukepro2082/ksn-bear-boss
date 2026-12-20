"""Estatisticas persistentes: trades enviadas/aceitas/recusadas, lucro, RAP/valor vs inicio."""
from __future__ import annotations

import time
from datetime import datetime, timezone

from market import _load, _save

COUNTERS = ("inbound_seen", "inbound_accepted", "inbound_declined", "inbound_ignored",
            "sent", "send_failed", "outbound_completed", "outbound_declined", "challenges")


class Stats:
    def __init__(self, path: str):
        self.path = path
        self.s = _load(path, {})
        self.s.setdefault("started_at", time.time())
        self.s.setdefault("counters", {k: 0 for k in COUNTERS})
        for k in COUNTERS:
            self.s["counters"].setdefault(k, 0)
        self.s.setdefault("snapshots", [])     # [t, rap_total, value_total, n_items]
        self.s.setdefault("ledger", [])        # trades concluidas: t, id, give, recv, kind
        self.s.setdefault("handled", {})       # trade_id -> acao (nao reprocessar)
        self.s.setdefault("sent", {})          # trade_id -> {t, user, give, recv}

    def save(self) -> None:
        _save(self.path, self.s)

    def inc(self, key: str, n: int = 1) -> None:
        self.s["counters"][key] = self.s["counters"].get(key, 0) + n

    def snapshot(self, rap: int, value: int, n: int) -> None:
        snaps = self.s["snapshots"]
        if snaps and time.time() - snaps[-1][0] < 1800:
            snaps[-1] = [time.time(), rap, value, n]
        else:
            snaps.append([time.time(), rap, value, n])
        del snaps[:-2000]

    def record_trade(self, trade_id, give: float, recv: float, kind: str) -> None:
        if any(str(x["id"]) == str(trade_id) for x in self.s["ledger"]):
            return
        self.s["ledger"].append({"t": time.time(), "id": trade_id, "give": give, "recv": recv, "kind": kind})

    def report(self, days: float | None = None) -> str:
        now = time.time()
        since = now - days * 86400 if days else 0.0
        c = self.s["counters"]
        led = [x for x in self.s["ledger"] if x["t"] >= since]
        give = sum(x["give"] for x in led)
        recv = sum(x["recv"] for x in led)
        snaps = [x for x in self.s["snapshots"] if x[0] >= since] or self.s["snapshots"][-1:]
        lines = [f"== Estatisticas {'(ultimos %g dias)' % days if days else '(desde o inicio)'} =="]
        lines.append(f"Inicio do bot: {_fmt(self.s['started_at'])}")
        lines.append(f"Recebidas: {c['inbound_seen']} | aceitas {c['inbound_accepted']} | "
                     f"recusadas {c['inbound_declined']} | ignoradas {c['inbound_ignored']}")
        sent = c["sent"]
        rate = c["outbound_completed"] / sent * 100 if sent else 0.0
        lines.append(f"Enviadas: {sent} | fecharam {c['outbound_completed']} ({rate:.1f}%) | "
                     f"recusadas/expiradas {c['outbound_declined']} | falhas de envio {c['send_failed']}")
        lines.append(f"Desafios 2FA: {c['challenges']}")
        if led:
            lines.append(f"Trades concluidas: {len(led)} | entreguei {give:,.0f} | recebi {recv:,.0f} | "
                         f"lucro {recv - give:+,.0f} | margem {(recv / give - 1) * 100 if give else 0:+.1f}%")
        else:
            lines.append("Trades concluidas: 0")
        if snaps:
            first, last = snaps[0], self.s["snapshots"][-1]
            lines.append(f"RAP:   {first[1]:,} -> {last[1]:,} ({_delta(first[1], last[1])})")
            lines.append(f"Valor: {first[2]:,} -> {last[2]:,} ({_delta(first[2], last[2])})")
            lines.append(f"Itens: {first[3]} -> {last[3]}   (referencia {_fmt(first[0])})")
        return "\n".join(lines)


def _delta(a: float, b: float) -> str:
    return f"{b - a:+,.0f}, {(b / a - 1) * 100:+.1f}%" if a else f"{b - a:+,.0f}"


def _fmt(t: float) -> str:
    return datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
