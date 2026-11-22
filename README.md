# exercise: flash-funded exercise of Greek options

`GreekFlashExerciser` exercises an in-the-money Greek option its owner holds, funded by v3-style flash
swaps on Aerodrome Slipstream (Base), in one transaction. The holder does not need the strike in its
wallet, and there is no lender: the pool pays out first, calls back, and is paid before the callback
returns.

Exercise pays the consideration and returns the collateral, so both directions swap first, over a
route of one or two pools ordered from the underlying to USDC:

- **Call**: `swap` sells `amount` underlying for USDC (exact input). In the callback: exercise (pay
  the strike, receive the underlying), pay the pool the underlying. The USDC left is the profit.
- **Put**: `swap` buys the strike's underlying (exact output). In the callback: exercise (deliver it,
  receive USDC), pay the pool the USDC it is owed. The USDC left is the profit.
- **Two pools** (the LSTs, which only trade against WETH): the first pool's callback swaps on the
  second (WETH/USDC), the exercise runs in the innermost callback, then each pool is paid on the
  way out. A call sells what the first pool paid; a put buys what the first pool is owed.

A pool checks it was paid after its callback, so a wrong pool, an OTM option or a pool that can't fill
reverts the whole tx. Then `profit >= minProfit` is checked. The swaps run to the min/max price;
`minProfit` is the slippage bound.

## Layout

| Path | What |
|---|---|
| `src/GreekFlashExerciser.sol` | The exerciser. One deployment per holder: the owner is immutable |
| `src/V3Quoter.sol` | Never deployed: quotes a pool by calling its real `swap` and reverting out of the callback |
| `artifacts/V3Quoter.runtime.hex` | Its runtime code, for an `eth_call` state override; `test/Artifacts.t.sol` keeps it equal to the build |
| `routes/base.json` | The 32 routes (pools, token path, measured depth) and what was left out |
| `research/aerodrome-flash.md` | Why Aerodrome, every market's depth, the scan scripts and raw quotes |

## Consumers

greekfi/maker vendors `routes/base.json` and `artifacts/V3Quoter.runtime.hex` into
`hedger/vendor/exercise/` with the commit they came from (`SOURCE`). Its `hedger/flash_exercise.py`
quotes the routes (eth_call of `V3Quoter` under a state override) and builds the calldata. To ship a
change here to the maker: merge here, copy the two files, update `SOURCE`, run the maker's tests.

## Interface

```solidity
function flashExercise(
    address option,      // Greek option from a trusted factory (v1.3, plus v2.0 if configured)
    uint256 amount,      // option tokens, raw (option decimals = collateral decimals)
    address[] pools,     // 1 or 2 v3-style pools, the underlying's first, ending in USDC
    uint256 minProfit,   // USDC raw the owner must net, else ProfitBelowMin
    uint256 deadline     // unix seconds, else DeadlinePassed
) external returns (uint256 profit); // owner only
constructor(address owner, address factory0, address factory1);
```

The contract calls only `token0()`, `token1()` and `swap()` on a pool and implements
`uniswapV3SwapCallback`, so it works on any Uniswap-v3-interface pool: Aerodrome Slipstream (which kept
the callback name) and Uniswap v3 itself. The routes use Aerodrome's "Canonical CL factory"
`0x9CB220581b91b0C83223012FE69688b92aD07a76`, the deepest venue for every asset measured (see
`research/aerodrome-flash.md`).

`V3Quoter` is never deployed. It quotes a pool by calling its real `swap` and reverting out of the
callback, so a quote equals what the exerciser gets in the same block.

## Approvals

- The owner calls `option.approve(exerciser, amount)` before each call, for the exact amount. The
  contract pulls exactly `amount` with `transferFrom`.
- Inside the innermost callback the contract approves the option's factory for exactly the strike
  (`toConsideration(amount, true)`) and resets it to 0 right after the exercise.

## Safety properties (tested)

- `flashExercise` is owner-only (`Unauthorized`). The owner is immutable; to change it, redeploy.
- `uniswapV3SwapCallback` runs only when `msg.sender` is the pool this contract is calling right now:
  the address is put in transient storage just before each `swap` and cleared on first use, so a stray
  caller, a pool outside our call, or a pool calling back twice is refused.
- The pools are not checked against a factory on chain: the owner chooses them, from
  `routes/base.json` (`test/fork/Routes.t.sol` checks every route's factory and tokens).
- The option must come from a trusted factory (`factory0`/`factory1`, immutable), the factory must
  list its receipt (`receipts(r)`), and the receipt must point back at the option (`UntrustedOption`).
- Route length 1 or 2 (`BadRoute`). An OTM exercise reverts (the strike can't be paid, or the
  buy-back costs more than the put paid).
- After each call the USDC, the underlying and (two pools) WETH are swept to the owner, so a partial
  fill hands back what wasn't sold. No allowances remain. The contract holds no ETH and has no
  `receive`.

## Pins

| what | commit | how verified |
|---|---|---|
| foundry-rs/forge-std | `ee93fdc45d1e5e4dee883afe0103109881a83549` (v1.9.7-2) | same as example-hook and v4-template |
| solc | `0.8.26` exactly (`auto_detect_solc = false`), evm `cancun`, no metadata hash | `artifacts/V3Quoter.runtime.hex` is built with these settings; changing them changes it |
| forge used for tests | 1.7.1 | |

No other dependencies: the pool and Greek interfaces are declared in the source.

Set up after a clone:

```sh
git submodule update --init lib/forge-std
```

## Tests

```sh
forge test --no-match-path 'test/fork/*'    # unit tests (fixed-price v3-style mock pools, mock Greek options)
ALCHEMY_API_KEY=... forge test -vv        # plus the Base fork tests through Alchemy
```

The fork tests read the key from `${ALCHEMY_API_KEY}` in `foundry.toml` and skip when it's unset.
`test/fork/Routes.t.sol` checks every route in `routes/base.json` at the latest block: the pools come
from the factory, trade the route's tokens, have liquidity, and end in USDC. `test/fork/BaseFork.t.sol`
pins block 60,625,000 and run against the real Aerodrome pools and the real v1.3 factory.
Covered: WETH and cbBTC (8 decimals) calls and puts on one pool; cbETH, weETH and wstETH calls and
cbETH and weETH puts through WETH; the maker's real held cbETH C2067, which reverts before expiry, in
the window (OTM at the fork block) and after the deadline; minProfit, wrong caller, a callback from
the real pool outside our call, and the deadline. Profit equals `V3Quoter`'s quote less the strike,
to the unit.

The Coinbase tokenized stocks can't be forked: their code is the single byte `0xef` and the Base node
implements the token natively (a forked EVM can't run it). Their pools take the same callback; the
quote path for them is checked against the live chain (eth_call), and the token's `transfer` and
`approve` return `true` like a standard ERC-20.

Unit tests also cover both token orders in every pool, partial fills (the unsold underlying or WETH
comes back), a route that never reaches USDC, a stray contract calling back mid-swap, and a pool
replaying its callback.

## Base addresses (verified on chain, block ~60.62M)

| | address |
|---|---|
| Aerodrome Slipstream CL factory | `0x9CB220581b91b0C83223012FE69688b92aD07a76` |
| WETH/USDC (ts 50), the second pool of every LST route | `0x4A7af46bC8aBc00048c6c7920a1488DAF568366c` |
| Greek factory v1.3 | `0x9999999999906A9a5B3CFB1151Ac6812B3042191` |
| Greek factory v2.0 (legacy) | `0x9999999999995aa18A8944e311ce792a9b90A8b1` |
| WETH | `0x4200000000000000000000000000000000000006` |
| USDC | `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913` |

## Deploying (not done yet for the maker)

```sh
forge create src/GreekFlashExerciser.sol:GreekFlashExerciser \
  --rpc-url "https://base-mainnet.g.alchemy.com/v2/$ALCHEMY_API_KEY" --account <holder keystore> \
  --constructor-args <holder EOA> 0x9999999999906A9a5B3CFB1151Ac6812B3042191 \
  0x9999999999995aa18A8944e311ce792a9b90A8b1
```

The deploy costs about 1.4M gas (estimated on Base). A flash exercise costs about 0.50-0.53M gas on one pool and 0.76-0.97M on two in the fork tests, plus
the approve. Send it with a low priority fee: the Aerodrome pools charge a fee that grows with it
(an MEV tax), which `minProfit` must absorb.
