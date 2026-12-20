"""Dados de mercado: valores do Rolimons + historico de vendas da Roblox, com cache em disco."""
from __future__ import annotations

import json
import os
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from typing import Optional

from rbx import UA, Roblox, RobloxError
from valuation import Holding, ItemInfo, detect_projection, parse_resale_points

ROLIMONS_URL = "https://www.rolimons.com/itemapi/itemdetails"
ROLI_CREATE_AD = "https://api.rolimons.com/tradeads/v1/createad"
ROLI_RECENT_ADS = "https://api.rolimons.com/tradeads/v1/getrecentads"
# Tags de pedido aceitas pelo Rolimons (nomes usados por clientes publicos).
ROLI_TAGS = {"any", "demand", "rares", "robux", "upgrade", "downgrade", "rap", "wishlist", "projecteds", "adds"}
# Layout do array por item (documentado pelo Rolimons e usado por varios clientes):
# 0 name, 1 acronym, 2 rap, 3 value, 4 default_value, 5 demand, 6 trend, 7 projected, 8 hyped, 9 rare


class Market:
    def __init__(self, rbx: Roblox, cfg: dict, data_dir: str, log=print):
        self.rbx, self.cfg, self.dir, self.log = rbx, cfg, data_dir, log
        self.items: dict[int, list] = {}
        self.items_at = 0.0
        self.hist_path = os.path.join(data_dir, "history_cache.json")
        self.hist: dict = _load(self.hist_path, {})

    def refresh_values(self, force: bool = False) -> None:
        ttl = float(self.cfg.get("rolimons_refresh_s", 600))
        if self.items and not force and time.time() - self.items_at < ttl:
            return
        req = urllib.request.Request(ROLIMONS_URL, headers={"User-Agent": UA})
        with urllib.request.urlopen(req, timeout=30) as r:
            data = json.loads(r.read().decode())
        if not data.get("success") or not isinstance(data.get("items"), dict):
            raise RuntimeError(f"Rolimons itemdetails inesperado: {str(data)[:200]}")
        self.items = {int(k): v for k, v in data["items"].items() if isinstance(v, list) and len(v) >= 10}
        self.items_at = time.time()
        self.log(f"[rolimons] {len(self.items)} itens carregados")

    def collectible_id(self, asset_id: int) -> Optional[str]:
        c = self.hist.get(str(asset_id)) or {}
        if c.get("cid"):
            return c["cid"]
        cid = self.rbx.collectible_item_id(asset_id)
        self.hist.setdefault(str(asset_id), {"t": 0, "points": []})["cid"] = cid
        _save(self.hist_path, self.hist)
        return cid

    # ----- Rolimons trade ads -----
    def post_trade_ad(self, roli_verification: str, player_id: int, offer_ids: list[int],
                      request_ids: list[int], tags: list[str]) -> tuple[bool, str]:
        body = {"player_id": player_id, "offer_item_ids": offer_ids[:4],
                "request_item_ids": request_ids[:4], "request_tags": [t for t in tags if t in ROLI_TAGS][:4]}
        req = urllib.request.Request(ROLI_CREATE_AD, data=json.dumps(body).encode(), method="POST", headers={
            "User-Agent": UA, "Content-Type": "application/json", "Cookie": f"_RoliVerification={roli_verification}"})
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return r.status == 201, r.read().decode("utf-8", "replace")[:200]
        except urllib.error.HTTPError as e:
            return False, f"HTTP {e.code}: {e.read().decode('utf-8', 'replace')[:200]}"

    def recent_ad_user_ids(self) -> list[int]:
        """Usuarios que anunciaram trade agora no Rolimons = parceiros ativos.
        Layout de cada anuncio NAO confirmado: aceita lista com o id do jogador no indice 2
        ou dict com 'player_id'/'user_id'; qualquer outra coisa e ignorada."""
        req = urllib.request.Request(ROLI_RECENT_ADS, headers={"User-Agent": UA})
        with urllib.request.urlopen(req, timeout=30) as r:
            data = json.loads(r.read().decode())
        out = []
        for ad in data.get("trade_ads") or []:
            uid = None
            if isinstance(ad, list) and len(ad) > 2:
                uid = ad[2]
            elif isinstance(ad, dict):
                uid = ad.get("player_id") or ad.get("user_id")
            if isinstance(uid, int) and uid > 0:
                out.append(uid)
        return out

    def _history(self, asset_id: int) -> list:
        ttl = float(self.cfg.get("history_refresh_s", 6 * 3600))
        key = str(asset_id)
        c = self.hist.get(key)
        if c and time.time() - c["t"] < ttl:
            return c["points"]
        points = []
        try:
            cid = c.get("cid") if c else None
            cid = cid or self.rbx.collectible_item_id(asset_id)
            if cid:
                raw = self.rbx.resale_data(cid)
                points = [[d.isoformat(), v] for d, v in parse_resale_points(raw)]
        except RobloxError as e:
            self.log(f"[historico] {asset_id}: {e}")
            cid = c.get("cid") if c else None
        self.hist[key] = {"t": time.time(), "cid": cid, "points": points}
        _save(self.hist_path, self.hist)
        return points

    def info(self, asset_id: int, with_history: bool = True) -> ItemInfo:
        row = self.items.get(asset_id)
        if row:
            it = ItemInfo(asset_id, str(row[0]), int(row[2] or 0), int(row[3] if row[3] is not None else -1),
                          int(row[5] if row[5] is not None else -1), int(row[6] if row[6] is not None else -1),
                          row[7] == 1, row[8] == 1, row[9] == 1)
        else:
            it = ItemInfo(asset_id, f"asset {asset_id}", 0, -1)
        if with_history:
            pts = [(datetime.fromisoformat(d), v) for d, v in self._history(asset_id)]
            it.projection = detect_projection(it.rap, pts, datetime.now(timezone.utc),
                                              self.cfg.get("projection", {}))
        return it

    # ----- conversao das respostas v2 em Holdings -----
    def holdings_from_entries(self, entries: list[dict], with_history: bool = True) -> list[Holding]:
        out = []
        for e in entries:
            aid = _asset_id(e)
            if aid is None:
                continue
            for inst in (e.get("instances") or [e]):
                iid = inst.get("collectibleItemInstanceId")
                if not iid:
                    continue
                out.append(Holding(str(iid), self.info(aid, with_history), inst.get("serialNumber"),
                                   bool(inst.get("isOnHold", False))))
        return out


def _asset_id(e: dict) -> Optional[int]:
    t = e.get("itemTarget") or {}
    for v in (t.get("targetId"), e.get("assetId")):
        try:
            if v is not None:
                return int(v)
        except (TypeError, ValueError):
            pass
    return None


def _load(path: str, default):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def _save(path: str, obj) -> None:
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False, indent=1)
    os.replace(tmp, path)
