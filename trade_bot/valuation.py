"""Logica pura de avaliacao: sem rede, sem disco. Tudo aqui e testavel isolado.

Convencoes:
- valores em Robux (inteiros ou float), datas como datetime UTC.
- price_points: lista de (datetime, preco_medio_do_dia) vinda do resale-data da Roblox.
"""
from __future__ import annotations

import itertools
import statistics
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from typing import Iterable, Optional

# Enums do Rolimons (itemdetails, indices 5 e 6). -1 = nao atribuido.
DEMAND_NAMES = {-1: "?", 0: "Terrible", 1: "Low", 2: "Normal", 3: "High", 4: "Amazing"}
TREND_NAMES = {-1: "?", 0: "Lowering", 1: "Unstable", 2: "Stable", 3: "Raising", 4: "Fluctuating"}

ROBUX_TRADE_FEE = 0.30  # Robux recebido em trade chega com 30% a menos.
MAX_ITEMS_PER_SIDE = 4


@dataclass
class ProjectionReport:
    projected: bool                  # nao aceitar receber este item
    reasons: list[str] = field(default_factory=list)
    baseline: Optional[float] = None  # preco "real" antes do pico
    recent: Optional[float] = None
    momentum: Optional[float] = None  # mediana 30d / mediana 30-90d (1.0 = parado)
    has_history: bool = False


@dataclass
class ItemInfo:
    asset_id: int
    name: str
    rap: int
    value: int            # -1 = sem valor no Rolimons
    demand: int = -1
    trend: int = -1
    rolimons_projected: bool = False
    hyped: bool = False
    rare: bool = False
    projection: Optional[ProjectionReport] = None

    @property
    def is_projected(self) -> bool:
        return self.rolimons_projected or bool(self.projection and self.projection.projected)


@dataclass
class Holding:
    """Uma copia concreta de um item (o que entra na trade)."""
    instance_id: str
    item: ItemInfo
    serial: Optional[int] = None
    on_hold: bool = False


def _median(xs: list[float]) -> Optional[float]:
    return statistics.median(xs) if xs else None


def detect_projection(rap: int, price_points: Iterable[tuple[datetime, float]], now: datetime,
                      cfg: dict) -> ProjectionReport:
    """Detecta RAP inflado: compara o preco recente/RAP com a linha de base anterior.

    Exemplo do alvo: item de RAP 200 vendido varias vezes por 5000 nos ultimos dias.
    """
    recent_days = int(cfg.get("recent_days", 14))
    base_days = int(cfg.get("baseline_days", 90))
    min_points = int(cfg.get("min_history_points", 5))
    spike = float(cfg.get("spike_ratio", 1.6))
    long_growth = float(cfg.get("long_growth_ratio", 3.0))

    pts = [(d, float(v)) for d, v in price_points if v and v > 0]
    rep = ProjectionReport(projected=False)
    recent = [v for d, v in pts if d >= now - timedelta(days=recent_days)]
    base = [v for d, v in pts if now - timedelta(days=base_days) <= d < now - timedelta(days=recent_days)]
    rep.recent = _median(recent)
    rep.baseline = _median(base)
    rep.has_history = len(base) >= min_points

    last30 = [v for d, v in pts if d >= now - timedelta(days=30)]
    prev = [v for d, v in pts if now - timedelta(days=90) <= d < now - timedelta(days=30)]
    if len(last30) >= 3 and len(prev) >= min_points:
        rep.momentum = _median(last30) / _median(prev)

    if not rep.has_history:
        return rep
    b = rep.baseline
    if rap > 0 and rap >= b * spike:
        rep.projected = True
        rep.reasons.append(f"RAP {rap} >= {spike:g}x base {b:.0f}")
    if rep.recent is not None and rep.recent >= b * spike:
        rep.projected = True
        rep.reasons.append(f"vendas recentes {rep.recent:.0f} >= {spike:g}x base {b:.0f}")
    old = [v for d, v in pts if now - timedelta(days=180) <= d < now - timedelta(days=90)]
    if rep.recent is not None and len(old) >= min_points and rep.recent >= _median(old) * long_growth:
        rep.projected = True
        rep.reasons.append(f"subiu {rep.recent / _median(old):.1f}x em ~3-6 meses")
    return rep


def safe_value(it: ItemInfo) -> float:
    """Valor base do item ignorando inflacao: valor do Rolimons, senao RAP, senao base historica."""
    if it.value > 0:
        return float(it.value)
    if it.is_projected and it.projection and it.projection.baseline:
        return min(float(it.rap), it.projection.baseline)
    return float(it.rap)


def effective_value(it: ItemInfo, cfg: dict) -> float:
    """Valor ajustado pela 'qualidade': demanda, tendencia e momentum do preco."""
    v = safe_value(it)
    v *= float(cfg.get("demand_mult", {}).get(str(it.demand), 1.0))
    v *= float(cfg.get("trend_mult", {}).get(str(it.trend), 1.0))
    if it.projection and it.projection.momentum is not None:
        lo, hi = cfg.get("momentum_clamp", [0.9, 1.1])
        v *= max(lo, min(hi, it.projection.momentum))
    return v


@dataclass
class Verdict:
    accept: bool
    give_value: float
    recv_value: float
    give_eff: float
    recv_eff: float
    reasons: list[str]

    @property
    def margin(self) -> float:
        return (self.recv_value - self.give_value) / self.give_value if self.give_value else 0.0


def evaluate_trade(give: list[Holding], give_robux: int, recv: list[Holding], recv_robux: int,
                   cfg: dict) -> Verdict:
    """Decide se uma trade compensa. give = o que EU entrego, recv = o que eu recebo."""
    reasons: list[str] = []
    ok = True
    give_v = sum(safe_value(h.item) for h in give) + give_robux
    recv_v = sum(safe_value(h.item) for h in recv) + recv_robux * (1 - ROBUX_TRADE_FEE)
    give_e = sum(effective_value(h.item, cfg) for h in give) + give_robux
    recv_e = sum(effective_value(h.item, cfg) for h in recv) + recv_robux * (1 - ROBUX_TRADE_FEE)

    if give_robux > 0 and not cfg.get("allow_giving_robux", False):
        ok = False
        reasons.append(f"pede {give_robux} Robux meus")
    min_demand = int(cfg.get("min_demand_receive", 1))
    for h in recv:
        it = h.item
        if it.is_projected:
            ok = False
            why = "; ".join(it.projection.reasons) if it.projection and it.projection.reasons else "Rolimons"
            reasons.append(f"{it.name} PROJETADO ({why})")
        if it.value <= 0 and not (it.projection and it.projection.has_history):
            if cfg.get("reject_unvalued_without_history", True):
                ok = False
                reasons.append(f"{it.name} sem valor e sem historico de vendas")
        if it.demand != -1 and it.demand < min_demand:
            ok = False
            reasons.append(f"{it.name} demanda {DEMAND_NAMES.get(it.demand)}")
        if it.trend == 0 and cfg.get("reject_lowering_receive", True):
            ok = False
            reasons.append(f"{it.name} em queda")
    for name in cfg.get("never_give", []):
        if any(str(h.item.asset_id) == str(name) or h.item.name == name for h in give):
            ok = False
            reasons.append(f"{name} esta em never_give")
    if give_v <= 0:
        if recv_v <= 0:
            ok = False
            reasons.append("trade vazia")
    else:
        need = 1 + float(cfg.get("min_margin", 0.08))
        if recv_v < give_v * need:
            ok = False
            reasons.append(f"valor {recv_v:.0f} < {need:.2f}x de {give_v:.0f}")
        if recv_e < give_e:
            ok = False
            reasons.append(f"ajustado por demanda/tendencia {recv_e:.0f} < {give_e:.0f}")
    if ok:
        reasons.append(f"lucro {recv_v - give_v:+.0f} ({(recv_v / give_v - 1) * 100:+.1f}%)")
    return Verdict(ok, give_v, recv_v, give_e, recv_e, reasons)


def build_offer(mine: list[Holding], theirs: list[Holding], cfg: dict
                ) -> Optional[tuple[list[Holding], list[Holding], Verdict]]:
    """Procura a melhor combinacao (ate 4x4) que me da lucro mas que ainda e plausivel
    para o outro lado aceitar (pedido acima de max_ask_margin ninguem aceita)."""
    max_ask = 1 + float(cfg.get("max_ask_margin", 0.25))
    top = int(cfg.get("offer_search_top", 10))
    max_side = min(int(cfg.get("max_items_per_side", 3)), MAX_ITEMS_PER_SIDE)
    mine = sorted((h for h in mine if not h.on_hold and not h.item.is_projected),
                  key=lambda h: -safe_value(h.item))[:top]
    theirs = sorted((h for h in theirs if not h.on_hold), key=lambda h: -safe_value(h.item))[:top]
    best = None
    for gn in range(1, max_side + 1):
        for give in itertools.combinations(mine, gn):
            gv = sum(safe_value(h.item) for h in give)
            if gv <= 0:
                continue
            for rn in range(1, max_side + 1):
                for recv in itertools.combinations(theirs, rn):
                    rv = sum(safe_value(h.item) for h in recv)
                    if rv > gv * max_ask:
                        continue
                    v = evaluate_trade(list(give), 0, list(recv), 0, cfg)
                    if not v.accept:
                        continue
                    key = v.recv_eff - v.give_eff
                    if best is None or key > best[0]:
                        best = (key, list(give), list(recv), v)
    return None if best is None else best[1:]


def snipe_decision(it: ItemInfo, price: int, cfg: dict) -> tuple[bool, str]:
    """Compra uma revenda so se estiver abaixo do valor real com desconto minimo e o item for saudavel."""
    if price <= 0:
        return False, "preco invalido"
    if it.is_projected:
        return False, "projetado"
    if it.value <= 0 and cfg.get("snipe_valued_only", True):
        return False, "sem valor no Rolimons"
    if it.demand != -1 and it.demand < int(cfg.get("snipe_min_demand", 2)):
        return False, f"demanda {DEMAND_NAMES.get(it.demand)}"
    if it.trend == 0:
        return False, "em queda"
    if price > int(cfg.get("snipe_max_price", 0)):
        return False, f"acima de snipe_max_price"
    fair = safe_value(it)
    need = fair * (1 - float(cfg.get("snipe_min_discount", 0.2)))
    if price > need:
        return False, f"{price} > {need:.0f} ({fair:.0f} - desconto)"
    return True, f"{price} vs valor {fair:.0f} ({(1 - price / fair) * 100:.0f}% abaixo)"


def parse_resale_points(data: dict) -> list[tuple[datetime, float]]:
    out = []
    for p in data.get("priceDataPoints") or []:
        try:
            d = datetime.fromisoformat(str(p["date"]).replace("Z", "+00:00"))
            if d.tzinfo is None:
                d = d.replace(tzinfo=timezone.utc)
            out.append((d, float(p["value"])))
        except (KeyError, ValueError, TypeError):
            continue
    return out
