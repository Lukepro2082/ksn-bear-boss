"""LKT - interface de terminal (Termux / a-Shell) para o trade bot.

  python lkt.py

Tela de login (cookie .ROBLOSECURITY, digitado oculto ou colado da area de transferencia
do Termux), depois um menu com tudo que o bot faz. Sem dependencias.
"""
from __future__ import annotations

import getpass
import json
import os
import shutil
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import bot as B  # noqa: E402
from rbx import Roblox, RobloxError  # noqa: E402
from stats import Stats  # noqa: E402

CONFIG = os.path.join(HERE, "config.json")
EXAMPLE = os.path.join(HERE, "config.example.json")

C = {"r": "\033[0m", "b": "\033[1m", "dim": "\033[2m", "red": "\033[31m", "grn": "\033[32m",
     "yel": "\033[33m", "cya": "\033[36m", "mag": "\033[35m"}
if not sys.stdout.isatty() or os.environ.get("NO_COLOR"):
    C = {k: "" for k in C}

BANNER = r"""
 ██╗     ██╗  ██╗████████╗
 ██║     ██║ ██╔╝╚══██╔══╝
 ██║     █████╔╝    ██║
 ██║     ██╔═██╗    ██║
 ███████╗██║  ██╗   ██║
 ╚══════╝╚═╝  ╚═╝   ╚═╝"""


def clear() -> None:
    print("\033[2J\033[H", end="") if C["r"] else print()


def header(sub: str = "") -> None:
    clear()
    print(f"{C['cya']}{C['b']}{BANNER}{C['r']}")
    print(f"{C['dim']} Limited trading bot{C['r']}  {sub}\n")


def pause() -> None:
    input(f"\n{C['dim']}Enter para voltar...{C['r']}")


def ask(prompt: str) -> str:
    try:
        return input(f"{C['yel']}{prompt}{C['r']}").strip()
    except EOFError:
        return ""


def load_cfg() -> dict:
    if not os.path.exists(CONFIG):
        shutil.copyfile(EXAMPLE, CONFIG)
    with open(CONFIG, encoding="utf-8") as f:
        return json.load(f)


def save_cfg(cfg: dict) -> None:
    tmp = CONFIG + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2, ensure_ascii=False)
    os.replace(tmp, CONFIG)
    try:
        os.chmod(CONFIG, 0o600)
    except OSError:
        pass


def clipboard() -> str:
    """Le a area de transferencia pelo Termux:API (pkg install termux-api), se existir."""
    if not shutil.which("termux-clipboard-get"):
        return ""
    try:
        return subprocess.run(["termux-clipboard-get"], capture_output=True, text=True, timeout=10).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def try_login(cookie: str, totp: str = "") -> tuple[int, str] | str:
    try:
        r = Roblox(cookie, totp, 0.5, log=lambda *_: None)
        return r.login()
    except ValueError as e:
        return str(e)
    except RobloxError as e:
        return "cookie recusado (expirado ou invalido)" if e.status in (401, 403) else str(e)
    except OSError as e:
        return f"sem conexao: {e}"


def login_screen(cfg: dict) -> tuple[int, str]:
    saved = cfg.get("cookie", "")
    if "_|WARNING" in saved and "COLE_SEU" not in saved:
        header("verificando sessao salva...")
        res = try_login(saved, cfg.get("totp_secret", ""))
        if isinstance(res, tuple):
            return res
        print(f"{C['red']}Sessao salva falhou: {res}{C['r']}\n")
        time.sleep(1.5)
    while True:
        header("login")
        print(" Entre com o cookie .ROBLOSECURITY da sua conta.")
        print(f" {C['dim']}Ele fica so neste aparelho, em config.json.{C['r']}\n")
        print(f" {C['b']}1{C['r']}) colar da area de transferencia (Termux:API)")
        print(f" {C['b']}2{C['r']}) digitar/colar (oculto)")
        print(f" {C['b']}0{C['r']}) sair\n")
        op = ask(" > ")
        if op == "0":
            sys.exit(0)
        cookie = clipboard() if op == "1" else getpass.getpass(" cookie: ").strip() if op == "2" else ""
        if op == "1" and not cookie:
            print(f"{C['red']} Area de transferencia vazia ou termux-api nao instalado "
                  f"(pkg install termux-api + app Termux:API).{C['r']}")
            time.sleep(2)
            continue
        if not cookie:
            continue
        print(f"{C['dim']} conectando...{C['r']}")
        res = try_login(cookie, cfg.get("totp_secret", ""))
        if isinstance(res, tuple):
            cfg["cookie"] = cookie
            save_cfg(cfg)
            return res
        print(f"{C['red']} Falhou: {res}{C['r']}")
        time.sleep(2)


def onoff(v: bool) -> str:
    return f"{C['grn']}ON {C['r']}" if v else f"{C['red']}OFF{C['r']}"


TOGGLES = [("dry_run", "Modo simulacao (dry_run)"), ("auto_accept", "Aceitar sozinho"),
           ("auto_decline", "Recusar sozinho"), ("auto_send", "Enviar ofertas"),
           ("trade_ads.enabled", "Anuncios no Rolimons"), ("sniper.enabled", "Sniper"),
           ("partners_from_rolimons_ads", "Parceiros pelos anuncios")]
NUMBERS = [("min_margin", "Margem minima (0.08 = 8%)"), ("max_ask_margin", "Margem maxima pedida"),
           ("max_sends_per_hour", "Ofertas por hora"), ("cycle_interval_s", "Intervalo do ciclo (s)"),
           ("sniper.max_price", "Sniper: preco maximo"), ("sniper.daily_budget", "Sniper: gasto por dia")]


def _get(cfg: dict, key: str):
    d = cfg
    for k in key.split(".")[:-1]:
        d = d.setdefault(k, {})
    return d, key.split(".")[-1]


def settings(cfg: dict) -> None:
    while True:
        header("configuracoes")
        for i, (k, label) in enumerate(TOGGLES, 1):
            d, leaf = _get(cfg, k)
            print(f" {C['b']}{i}{C['r']}) {onoff(bool(d.get(leaf, False)))} {label}")
        base = len(TOGGLES)
        for i, (k, label) in enumerate(NUMBERS, base + 1):
            d, leaf = _get(cfg, k)
            print(f" {C['b']}{i}{C['r']}) {label}: {C['cya']}{d.get(leaf)}{C['r']}")
        print(f" {C['b']}0{C['r']}) voltar")
        op = ask("\n > ")
        if op in ("0", ""):
            save_cfg(cfg)
            return
        if not op.isdigit() or not 1 <= int(op) <= base + len(NUMBERS):
            continue
        n = int(op)
        if n <= base:
            d, leaf = _get(cfg, TOGGLES[n - 1][0])
            d[leaf] = not bool(d.get(leaf, False))
            if leaf == "dry_run" and not d[leaf]:
                print(f"{C['yel']} Modo real: o bot vai agir na sua conta conforme as opcoes ligadas.{C['r']}")
                time.sleep(1.5)
        else:
            d, leaf = _get(cfg, NUMBERS[n - base - 1][0])
            v = ask(f" novo valor para {NUMBERS[n - base - 1][1]}: ")
            try:
                d[leaf] = int(v) if v.isdigit() else float(v)
            except ValueError:
                pass
        save_cfg(cfg)


def run_loop(cfg: dict) -> None:
    header("rodando  (Ctrl+C para voltar ao menu)")
    bot = B.Bot(cfg)
    bot.start()
    interval = float(cfg.get("cycle_interval_s", 120))
    try:
        while True:
            try:
                bot.cycle()
                print(f"{C['dim']}{bot.stats.report(1).splitlines()[2]}{C['r']}")
            except (RobloxError, RuntimeError, OSError, ValueError, KeyError) as e:
                B.log(f"[ciclo] erro: {e}")
            time.sleep(interval)
    except KeyboardInterrupt:
        bot.stats.save()


def menu(cfg: dict, uid: int, name: str) -> None:
    stats_path = os.path.join(B.DATA, "stats.json")
    while True:
        st = Stats(stats_path)
        snap = st.s["snapshots"][-1] if st.s["snapshots"] else None
        header(f"{C['grn']}● {name}{C['r']} ({uid})")
        mode = f"{C['yel']}SIMULACAO{C['r']}" if cfg.get("dry_run", True) else f"{C['red']}{C['b']}REAL{C['r']}"
        print(f" Modo: {mode}   " + (f"RAP {snap[1]:,}  Valor {snap[2]:,}  Itens {snap[3]}" if snap else "sem dados ainda"))
        print(f"""
 {C['b']}1{C['r']}) Iniciar bot (loop)
 {C['b']}2{C['r']}) Rodar um ciclo
 {C['b']}3{C['r']}) Estatisticas
 {C['b']}4{C['r']}) Historico
 {C['b']}5{C['r']}) Analisar item
 {C['b']}6{C['r']}) Gerar dashboard (HTML)
 {C['b']}7{C['r']}) Configuracoes
 {C['b']}8{C['r']}) Diagnostico da API (probe)
 {C['b']}9{C['r']}) Sair da conta (apaga o cookie)
 {C['b']}0{C['r']}) Fechar""")
        op = ask("\n > ")
        try:
            if op == "1":
                run_loop(cfg)
            elif op == "2":
                header("um ciclo")
                b = B.Bot(cfg)
                b.start()
                b.cycle()
                print("\n" + b.stats.report())
                pause()
            elif op == "3":
                header("estatisticas")
                print(st.report(30) + "\n\n" + st.report())
                pause()
            elif op == "4":
                header("historico")
                print(st.history(40))
                pause()
            elif op == "5":
                aid = ask(" assetId: ")
                if aid.isdigit():
                    header(f"item {aid}")
                    b = B.Bot(cfg)
                    b.start()
                    B.cmd_check(b, int(aid))
                    pause()
            elif op == "6":
                st.dashboard(B.DASHBOARD)
                print(f"\n gerado: {B.DASHBOARD}")
                if shutil.which("termux-open"):
                    subprocess.run(["termux-open", B.DASHBOARD], check=False)
                pause()
            elif op == "7":
                settings(cfg)
            elif op == "8":
                header("probe")
                b = B.Bot(cfg)
                b.start()
                B.cmd_probe(b)
                pause()
            elif op == "9":
                if ask(" Apagar o cookie salvo? (s/n) ").lower() == "s":
                    cfg["cookie"] = ""
                    save_cfg(cfg)
                    return
            elif op == "0":
                sys.exit(0)
        except (RobloxError, RuntimeError, OSError, ValueError) as e:
            print(f"{C['red']} erro: {e}{C['r']}")
            pause()
        except KeyboardInterrupt:
            pass


def main() -> None:
    os.makedirs(B.DATA, exist_ok=True)
    while True:
        cfg = load_cfg()
        uid, name = login_screen(cfg)
        menu(cfg, uid, name)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print(f"\n{C['r']}ate mais.")
