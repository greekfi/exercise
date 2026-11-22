"""Depth of v3-style pools for every market: sell (call exercise) and buy (put exercise), within 1% of mark.

  cd q && forge build && cd ..
  MARKETS_DIR=~/_greek/maker/markets/base uv run --no-project --with eth-abi --with eth-utils \
      --with 'eth-hash[pycryptodome]' python -I scan.py          # writes results.json

MARKETS_DIR is greekfi/maker's markets/base: each file's underlying, perp and rate source price the ladder.
"""
import json, os, sys, glob, urllib.request
from eth_abi import encode, decode
from eth_utils import keccak, to_checksum_address

HERE = os.path.dirname(os.path.abspath(__file__))
RPC = f"https://base-mainnet.g.alchemy.com/v2/{os.environ['ALCHEMY_API_KEY']}"
QADDR = "0x00000000000000000000000000000000000Ab0de"
QCODE = json.load(open(f"{HERE}/q/out/Q.sol/Q.json"))["deployedBytecode"]["object"]
USDC = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"
WETH = "0x4200000000000000000000000000000000000006"
ZERO = "0x" + "0" * 40
LADDER = [250, 1_000, 2_500, 5_000, 10_000, 25_000, 50_000, 100_000, 250_000, 500_000, 1_000_000]

VENUES = [  # (name, factory, kind, params)
    ("uni-v3", "0x33128a8fC17869897dcE68Ed026d694621f6FDfD", "fee", [100, 500, 3000, 10000]),
    ("sushi-v3", "0xc35DADB65012eC5796536bD9864eD8773aBc74C4", "fee", [100, 500, 3000, 10000]),
    ("pancake-v3", "0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865", "fee", [100, 500, 2500, 10000]),
    ("aero-cl-5e7b", "0x5e7BB104d84c7CB9B682AaC2F3d509f5F406809A", "ts", None),
    ("aero-cl-f8f2", "0xf8f2eB4940CFE7d13603DDDD87f123820Fc061Ef", "ts", None),
    ("aero-cl-9cb2", "0x9CB220581b91b0C83223012FE69688b92aD07a76", "ts", None),
]


def sel(sig):
    return keccak(text=sig)[:4]


def rpc_batch(reqs):
    out = []
    for i in range(0, len(reqs), 40):
        chunk = [dict(jsonrpc="2.0", id=j, **r) for j, r in enumerate(reqs[i:i + 40])]
        body = json.dumps(chunk).encode()
        req = urllib.request.Request(RPC, body, {"content-type": "application/json"})
        res = sorted(json.load(urllib.request.urlopen(req, timeout=60)), key=lambda x: x["id"])
        out += res
    return out


def call_req(to, data, override=False):
    p = [{"to": to, "data": "0x" + data.hex()}, "latest"]
    if override:
        p.append({QADDR: {"code": QCODE}})
    return {"method": "eth_call", "params": p}


def calls(items, override=False):
    res = rpc_batch([call_req(t, d, override) for t, d in items])
    return [bytes.fromhex(r["result"][2:]) if "result" in r else None for r in res]


def hl_mids(dex=None):
    body = {"type": "allMids"} | ({"dex": dex} if dex else {})
    req = urllib.request.Request("https://api.hyperliquid.xyz/info", json.dumps(body).encode(),
                                 {"content-type": "application/json"})
    return {k: float(v) for k, v in json.load(urllib.request.urlopen(req, timeout=30)).items()}


def main():
    markets = [json.load(open(f)) for f in sorted(glob.glob(os.path.join(os.environ["MARKETS_DIR"], "*.json")))]
    mids = hl_mids() | hl_mids("xyz")
    eth = mids["ETH"]

    # rates
    rate_items = []
    for m in markets:
        r = m["rate"]
        if r["source"] == "share_multiplier":
            rate_items.append((m["underlying"]["address"], sel("multiplier()")))
        elif r["source"] == "chainlink":
            rate_items.append((r["feed"], sel("latestAnswer()")))
        else:
            rate_items.append(None)
    got = calls([x for x in rate_items if x])
    it = iter(got)
    for m, x in zip(markets, rate_items):
        if x is None:
            m["_rate"] = 1.0
        else:
            raw = next(it)
            m["_rate"] = int.from_bytes(raw, "big", signed=True) / 10 ** (m["rate"]["decimals"] or 18)
        m["_px"] = mids[m["perp"]] * m["_rate"]

    # tick spacings per Slipstream factory
    ts_res = calls([(f, sel("tickSpacings()")) for _, f, k, _ in VENUES if k == "ts"])
    it = iter(ts_res)
    venues = []
    for name, f, k, params in VENUES:
        if k == "ts":
            params = list(decode(["int24[]"], next(it))[0])
        venues.append((name, f, k, params))

    # pool discovery
    disc = []
    for m in markets:
        u = m["underlying"]["address"]
        quotes = [USDC] if u.lower() == WETH.lower() else [USDC] + ([WETH] if m["kind"] != "stock" else [WETH])
        for qt in quotes:
            for name, f, k, params in venues:
                for p in params:
                    sig = "getPool(address,address,uint24)" if k == "fee" else "getPool(address,address,int24)"
                    data = sel(sig) + encode(["address", "address", "uint24" if k == "fee" else "int24"], [u, qt, p])
                    disc.append((m, qt, name, p, f, data))
    res = calls([(f, d) for *_, f, d in disc])
    pools = []
    for (m, qt, name, p, f, _), r in zip(disc, res):
        if r and int.from_bytes(r, "big") != 0:
            pools.append(dict(m=m, quote=qt, venue=name, param=p, pool=to_checksum_address(r[12:32])))

    # quotes
    items, meta = [], []
    for P in pools:
        m = P["m"]
        u = m["underlying"]["address"]
        dec = m["underlying"]["decimals"]
        u_is0 = u.lower() < P["quote"].lower()
        for usd in LADDER:
            amt = int(usd / m["_px"] * 10 ** dec)
            if amt == 0:
                continue
            # sell underlying, exact input
            items.append((QADDR, sel("q(address,bool,int256)") + encode(["address", "bool", "int256"], [P["pool"], u_is0, amt])))
            meta.append((P, "sell", usd, amt, u_is0))
            # buy underlying, exact output
            items.append((QADDR, sel("q(address,bool,int256)") + encode(["address", "bool", "int256"], [P["pool"], not u_is0, -amt])))
            meta.append((P, "buy", usd, amt, u_is0))
    res = calls(items, override=True)
    for (P, side, usd, amt, u_is0), r in zip(meta, res):
        P.setdefault("q", {}).setdefault(side, {})
        if r is None:
            P["q"][side][usd] = ("err", None)
            continue
        status, a0, a1, raw = decode(["uint8", "int256", "int256", "bytes"], r)
        if status != 1:
            P["q"][side][usd] = (f"st{status}:{raw[:4].hex()}", None)
            continue
        du, dq = (a0, a1) if u_is0 else (a1, a0)
        qdec = 6 if P["quote"] == USDC else 18
        qusd = (1.0 if P["quote"] == USDC else eth) / 10 ** qdec
        if side == "sell":
            full = du == amt
            ratio = (-dq * qusd) / usd if full else 0.0
            P["q"][side][usd] = ("ok" if full else "partial", ratio)
        else:
            full = -du == amt
            ratio = (dq * qusd) / usd if full else 9.9
            P["q"][side][usd] = ("ok" if full else "partial", ratio)

    rows = []
    for P in pools:
        q = P.get("q", {})
        def depth(side):
            best = 0
            for usd in LADDER:
                st, ratio = q.get(side, {}).get(usd, ("na", None))
                if st == "ok" and ((side == "sell" and ratio >= 0.99) or (side == "buy" and ratio <= 1.01)):
                    best = usd
            return best
        statuses = sorted({v[0] for s in q.values() for v in s.values() if not v[0] in ("ok", "partial")})
        rows.append(dict(market=P["m"]["underlying"]["symbol"], kind=P["m"]["kind"], px=P["m"]["_px"],
                         quote="USDC" if P["quote"] == USDC else "WETH", venue=P["venue"], param=P["param"],
                         pool=P["pool"], sell_1pct=depth("sell"), buy_1pct=depth("buy"),
                         small_sell=q.get("sell", {}).get(1000, (None, None))[1], errors=statuses))
    json.dump(dict(eth=eth, rows=rows, markets=[(m["underlying"]["symbol"], m["kind"], m["_px"]) for m in markets]),
              open(f"{HERE}/results.json", "w"), indent=1, default=str)
    print(len(pools), "pools,", len(items), "quotes")


if __name__ == "__main__":
    main()
