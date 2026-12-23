"""Cliente HTTP da Roblox so com a stdlib (roda em Termux / a-Shell / Pydroid).

Endpoints usados e de onde vem o formato (nao medidos desta sessao: a rede daqui
nao alcanca roblox.com; conferidos em clientes publicos que usam a API v2):
- GET  users.roblox.com/v1/users/authenticated
- GET  trades.roblox.com/v1/trades/{Inbound|Outbound|Completed|Inactive}
- GET  trades.roblox.com/v2/trades/{id}          -> participantAOffer/participantBOffer
- GET  trades.roblox.com/v2/users/{id}/tradableItems
- GET  trades.roblox.com/v2/users/{id}/can-trade-with
- POST trades.roblox.com/v2/trades/send           -> senderOffer/recipientOffer
- POST trades.roblox.com/v1/trades/{id}/accept | /decline
- GET  economy.roblox.com/v2/assets/{assetId}/details -> CollectibleItemId
- GET  apis.roblox.com/marketplace-sales/v1/item/{collectibleItemId}/resale-data
- GET  apis.roblox.com/marketplace-sales/v1/item/{collectibleItemId}/resellers?limit=N  (sniper)
- POST apis.roblox.com/marketplace-sales/v1/item/{collectibleItemId}/purchase-resale  (sniper)
Use `python bot.py probe` no celular para ver as respostas cruas e confirmar.
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import json
import struct
import time
import uuid
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Optional

UA = "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36"


class RobloxError(Exception):
    def __init__(self, status: int, url: str, body: str):
        super().__init__(f"HTTP {status} {url}: {body[:300]}")
        self.status, self.url, self.body = status, url, body


class ChallengeRequired(Exception):
    """Roblox pediu 2FA para a acao e nao ha totp_secret (ou ele falhou)."""


def totp(secret_b32: str, t: Optional[float] = None, step: int = 30, digits: int = 6) -> str:
    key = base64.b32decode(secret_b32.replace(" ", "").upper() + "=" * (-len(secret_b32.replace(" ", "")) % 8))
    counter = int((time.time() if t is None else t) // step)
    h = hmac.new(key, struct.pack(">Q", counter), hashlib.sha1).digest()
    o = h[-1] & 0x0F
    code = (struct.unpack(">I", h[o:o + 4])[0] & 0x7FFFFFFF) % (10 ** digits)
    return str(code).zfill(digits)


class Roblox:
    def __init__(self, cookie: str, totp_secret: str = "", min_interval: float = 1.0, log=print):
        if not cookie or "_|WARNING" not in cookie:
            raise ValueError("cookie .ROBLOSECURITY ausente ou incompleto em config.json")
        self.cookie = cookie
        self.totp_secret = totp_secret.strip()
        self.csrf = ""
        self.min_interval = min_interval
        self._last = 0.0
        self.log = log
        self.user_id: Optional[int] = None
        self.user_name = ""

    # ---------------- nucleo ----------------
    def _raw(self, method: str, url: str, body: Any = None, extra: Optional[dict] = None):
        wait = self.min_interval - (time.time() - self._last)
        if wait > 0:
            time.sleep(wait)
        self._last = time.time()
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(url, data=data, method=method)
        req.add_header("Cookie", f".ROBLOSECURITY={self.cookie}")
        req.add_header("User-Agent", UA)
        req.add_header("Accept", "application/json")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        if self.csrf and method != "GET":
            req.add_header("x-csrf-token", self.csrf)
        for k, v in (extra or {}).items():
            req.add_header(k, v)
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return r.status, dict(r.headers), r.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            return e.code, dict(e.headers), e.read().decode("utf-8", "replace")

    def request(self, method: str, url: str, body: Any = None, extra: Optional[dict] = None,
                _challenge_done: bool = False) -> Any:
        for attempt in range(6):
            try:
                status, headers, text = self._raw(method, url, body, extra)
            except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
                self.log(f"[rede] {e}; tentando de novo")
                time.sleep(min(60, 2 ** attempt * 2))
                continue
            h = {k.lower(): v for k, v in headers.items()}
            if status == 403 and "x-csrf-token" in h and h["x-csrf-token"] != self.csrf:
                self.csrf = h["x-csrf-token"]
                continue
            if status == 429 or status >= 500:
                delay = min(120, 2 ** attempt * 5)
                self.log(f"[{status}] {url} -> esperando {delay}s")
                time.sleep(delay)
                continue
            if "rblx-challenge-id" in h and not _challenge_done:
                extra2 = self._solve_challenge(h)
                return self.request(method, url, body, {**(extra or {}), **extra2}, _challenge_done=True)
            if status >= 400:
                raise RobloxError(status, url, text)
            return json.loads(text) if text.strip() else {}
        raise RobloxError(0, url, "esgotou tentativas")

    def get(self, url: str) -> Any:
        return self.request("GET", url)

    def post(self, url: str, body: Any = None) -> Any:
        return self.request("POST", url, body if body is not None else {})

    # ---------------- 2FA (fluxo NAO verificado nesta sessao) ----------------
    def _solve_challenge(self, h: dict) -> dict:
        ctype = h.get("rblx-challenge-type", "")
        if ctype != "twostepverification" or not self.totp_secret:
            raise ChallengeRequired(f"Roblox pediu desafio '{ctype}'. Configure totp_secret "
                                    "(chave do autenticador) ou aprove a trade manualmente.")
        outer_id = h["rblx-challenge-id"]
        meta = json.loads(base64.b64decode(h["rblx-challenge-metadata"]))
        inner_id, action = meta["challengeId"], meta.get("actionType", "Generic")
        uid = meta.get("userId") or self.user_id
        ver = self.request("POST", f"https://twostepverification.roblox.com/v1/users/{uid}/challenges/authenticator/verify",
                           {"challengeId": inner_id, "actionType": action, "code": totp(self.totp_secret)},
                           _challenge_done=True)
        token = ver.get("verificationToken")
        if not token:
            raise ChallengeRequired(f"verify sem verificationToken: {ver}")
        cont_meta = json.dumps({"verificationToken": token, "rememberDevice": False,
                                "challengeId": inner_id, "actionType": action})
        self.request("POST", "https://apis.roblox.com/challenge/v1/continue",
                     {"challengeId": outer_id, "challengeType": "twostepverification",
                      "challengeMetadata": cont_meta}, _challenge_done=True)
        return {"rblx-challenge-id": outer_id, "rblx-challenge-type": "twostepverification",
                "rblx-challenge-metadata": base64.b64encode(cont_meta.encode()).decode()}

    # ---------------- endpoints ----------------
    def login(self) -> tuple[int, str]:
        me = self.get("https://users.roblox.com/v1/users/authenticated")
        self.user_id, self.user_name = int(me["id"]), me.get("name", "")
        return self.user_id, self.user_name

    def trade_list(self, kind: str, limit: int = 25) -> list[dict]:
        r = self.get(f"https://trades.roblox.com/v1/trades/{kind}?limit={limit}&sortOrder=Desc")
        return r.get("data", [])

    def trade_details(self, trade_id: int) -> dict:
        return self.get(f"https://trades.roblox.com/v2/trades/{trade_id}")

    def tradable_items(self, user_id: int, max_pages: int = 5) -> list[dict]:
        out, cursor = [], ""
        for _ in range(max_pages):
            q = urllib.parse.urlencode({"sortBy": "CreationTime", "sortOrder": "Desc", "limit": 50, "cursor": cursor})
            r = self.get(f"https://trades.roblox.com/v2/users/{user_id}/tradableItems?{q}")
            out.extend(r.get("items") or r.get("data") or [])
            cursor = r.get("nextPageCursor") or ""
            if not cursor:
                break
        return out

    def can_trade_with(self, user_id: int) -> bool:
        try:
            r = self.get(f"https://trades.roblox.com/v2/users/{user_id}/can-trade-with")
        except RobloxError:
            return False
        return bool(r.get("canTrade", False))

    def send_trade(self, their_id: int, give_ids: list[str], recv_ids: list[str]) -> Any:
        body = {"senderOffer": {"userId": self.user_id, "robux": 0, "collectibleItemInstanceIds": give_ids},
                "recipientOffer": {"userId": their_id, "robux": 0, "collectibleItemInstanceIds": recv_ids}}
        r = self.post("https://trades.roblox.com/v2/trades/send", body)
        return r.get("tradeId") or r.get("id")

    def accept(self, trade_id: int) -> None:
        self.post(f"https://trades.roblox.com/v1/trades/{trade_id}/accept")

    def decline(self, trade_id: int) -> None:
        self.post(f"https://trades.roblox.com/v1/trades/{trade_id}/decline")

    def collectible_item_id(self, asset_id: int) -> Optional[str]:
        r = self.get(f"https://economy.roblox.com/v2/assets/{asset_id}/details")
        return r.get("CollectibleItemId") or None

    def resale_data(self, collectible_item_id: str) -> dict:
        return self.get(f"https://apis.roblox.com/marketplace-sales/v1/item/{collectible_item_id}/resale-data")

    def resellers(self, collectible_item_id: str, limit: int = 10) -> list[dict]:
        r = self.get(f"https://apis.roblox.com/marketplace-sales/v1/item/{collectible_item_id}/resellers?limit={limit}")
        return r.get("data") or []

    def purchase_resale(self, collectible_item_id: str, listing: dict) -> dict:
        """Compra uma listagem de revenda. Campos confirmados em snipers publicos: collectibleItemId,
        collectibleItemInstanceId, collectibleProductId, expectedCurrency, expectedPrice,
        expectedPurchaserId, idempotencyKey. Os campos *Type/expectedSellerId NAO foram confirmados."""
        seller = listing.get("seller") or {}
        body = {"collectibleItemId": collectible_item_id,
                "collectibleItemInstanceId": listing.get("collectibleItemInstanceId"),
                "collectibleProductId": listing["collectibleProductId"],
                "expectedCurrency": 1,
                "expectedPrice": int(listing["price"]),
                "expectedPurchaserId": str(self.user_id),
                "expectedPurchaserType": "User",
                "expectedSellerId": seller.get("sellerId"),
                "expectedSellerType": seller.get("sellerType", "User"),
                "idempotencyKey": str(uuid.uuid4())}
        return self.post(f"https://apis.roblox.com/marketplace-sales/v1/item/{collectible_item_id}/purchase-resale", body)
