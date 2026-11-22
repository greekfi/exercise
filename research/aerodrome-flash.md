# Flash exercise on Aerodrome Slipstream: which markets, and why not v4

Measured 2026-11-21 around 23:00 local (2026-11-22 UTC), Base block about 60.62M, a Saturday. Every
read went through Alchemy `base-mainnet`. Reference prices are Hyperliquid marks (`ETH`, `BTC`,
`xyz:<TICKER>`) times each market's rate (Chainlink for the LSTs, `multiplier()` for the stocks).

## Bottom line

- Use **v3-style flash swaps on Aerodrome Slipstream's 0x9CB2 factory** ("Canonical CL factory",
  `0x9CB220581b91b0C83223012FE69688b92aD07a76`). The pool pays out first and calls back; the exercise
  runs in the callback. No lender (v4, Morpho) is needed.
- One pool to USDC covers **29 of the 42 markets** at ≥ $5k within 1%: WETH, cbBTC and 27 stocks. The
  LSTs have no usable USDC pool anywhere; they go **LST → WETH → USDC** over two pools, which adds
  cbETH, weETH and wstETH (32 routes). ezETH and nine stocks have no route.
- Uniswap v4 covered only WETH, cbBTC and cbETH (≤ ~2 cbETH); every stock and the other LSTs had nothing.
  0x9CB2 is the deepest venue, or within a hair of it, for every asset including WETH and cbBTC.
- All 57 pools on 0x9CB2 call back `uniswapV3SwapCallback` (checked by calling their real `swap`), so
  one contract works on them and on Uniswap v3.

## Method

`aerodrome-flash-scripts/scan.py` reads every `markets/base/*.json`, finds each underlying's pools
against USDC (and against WETH for crypto and LSTs) on Uniswap v3, Sushi v3, Pancake v3 and the three
Slipstream factories (`0x5e7B…`, `0xf8f2…`, `0x9CB2…`, every tick spacing each reports), then quotes
each pool at $250 to $1M, selling the underlying (exact input, for a call) and buying it (exact
output, for a put). Quotes come from `q/src/Q.sol` injected by an `eth_call` state override: it calls
the pool's real `swap` and reverts out of the callback with the deltas, so a returned quote also proves
the callback name. "Depth" is the largest rung that fills completely within 1% of the mark, net of fees.
258 pools, 5,676 quotes; raw output in `aerodrome-flash-scripts/results.json`.

The quotes run at gas price 0. The 0x9CB2 pools add a fee that grows with the priority fee (an MEV
tax), so live fills cost slightly more; send exercises with a low tip.

## Depth within 1%, sell / buy, USD

LSTs are against WETH (the WETH/USDC leg is $500k / $1M deep); everything else against USDC.

| Market | Against | Aerodrome 0x9CB2 | Best other venue |
|---|---|---|---|
| WETH | USDC | 500k / 1M (ts50) | 1M / 1M (Uniswap v3 0.3%) |
| cbBTC | USDC | 250k / 250k (ts50, ts100 the same) | 100k / 100k (Uniswap v3 0.05%) |
| cbETH | WETH | 250k / 1M (ts1) | 100k / 1k (Slipstream 0x5e7B ts1) |
| weETH | WETH | 50k / 10k (ts1) | 2k / 2k (Uniswap v3 0.01%) |
| wstETH | WETH | 25k / 2.5k (ts1) | 25k / 5k (Uniswap v3 0.01%) |
| ezETH | WETH | none | 2.5k / 5k (Uniswap v3 0.05%) |
| NFLXc | USDC | 250k / 100k | 0 |
| AAPLc | USDC | 100k / 100k | 5k / 2.5k (Uniswap v3 0.3%) |
| AMZNc | USDC | 100k / 250k | 5k / 5k (Slipstream 0xf8f2) |
| GOOGLc, METAc, MSFTc, ORCLc, SPCXc, TSLAc | USDC | 100k / 100k–250k | < 1k |
| AMDc, AVGOc, MSTRc, NVDAc, TTWOc | USDC | 50k / 10k–100k | < 2.5k |
| AAOIc, BEc, CRCLc, HIMSc, INTCc, LLYc, MUc, PLTRc | USDC | 25k / 5k–50k | 0 |
| LITEc, MRNAc | USDC | 10k / 10k | 0 |
| CRWVc, MRVLc, WDCc | USDC | 5k / 2.5k–5k | 0 |
| SKHYc | USDC | 1k / 2.5k | 0 |
| BIRDc, BMNRc, CBRSc, GMEc, NOWc, RDDTc, RIVNc, RKLBc | USDC | 0 | 0 |

The stock tickers are all ts10 pools; the routed pool for each is in `routes/base.json`.
NVDAc shows $50k here against ~$142k in `stock-liquidity.md` the night before: these pools' liquidity
is managed actively, and weekend marks drift from the pools. Re-quote at the 08:00 UTC expiry window.

Buy-side depth (puts) is the thinner side for weETH ($10k), wstETH ($2.5k), AVGOc ($10k) and BEc ($5k).

## What changed in the code

- `src/GreekFlashExerciser.sol`: v3 flash swaps over 1–2 pools instead of a v4 `unlock` (the v4
  version lived in greekfi/maker `contracts/` until 2026-11-21; see its docs/research/uniswap-v4-flash.md).
  Fork tests: profit equals the quote to the unit; 0.50–0.53M gas on one pool, 0.76–0.97M on two.
- `src/V3Quoter.sol`: the quoter consumers inject by state override (`artifacts/V3Quoter.runtime.hex`).
- `routes/base.json`: 32 routes. greekfi/maker's `hedger/flash_exercise.py` vendors them; quotes through `w3.eth.call(tx, "latest", override)`;
  a pool that would fill only partly is "too thin". Checked against the live chain for WETH, cbETH
  (both sides), NVDAc (both sides) and TSLAc; a 5,000-NVDAc call is refused (5,810 bps of impact).

## Not covered

- **Stocks in Foundry.** Their token code is the single byte `0xef` (the node implements them), so a
  fork can't run them; the contract path is the same as for WETH and cbBTC, and the quote path was
  checked live. The token's `transfer` and `approve` return `true`.
- **Stock market files still say `exercise.funding: off`**, so stock calls aren't quoted. Held stock
  options would now flash-exercise. Turning stock quoting on is a separate decision.
