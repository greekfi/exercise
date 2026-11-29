# CLAUDE.md

greekfi/exercise (private): `GreekFlashExerciseV3` exercises an ITM Greek option in one transaction, funded by v3-style
flash swaps on Aerodrome Slipstream (Base). `README.md` has the design, interface, approvals, safety properties and Base
addresses. Cross-repo facts (versions, addresses, maker): `~/_greek/AGENTS.md`.

## Commands

```sh
git submodule update --init lib/forge-std      # after a clone
forge build
forge test --no-match-path 'test/fork/*'       # unit tests, no network
forge test -vv                                 # plus Base fork tests; needs ALCHEMY_API_KEY in the env, skip without it
```

## Greek version: v1.3 only

- Trust only the v1.3 factory `0x9999999999906A9a5B3CFB1151Ac6812B3042191`. v2.0 is legacy: keep it out of deploys,
  tests, reviews and audit scope.
- The constructor takes the one trusted factory. There is no second factory slot.

## Rules

- Funding is plain v3 flash swaps on Aerodrome Slipstream over one or two pools; the second hop exists only for the
  LSTs (LST to WETH to USDC). Settled 2026-11-21: don't bring back Uniswap v4 or a lender.
- Compiler settings are pinned (solc 0.8.26, `cancun`, no metadata hash). `artifacts/V3Quoter.runtime.hex` is built
  with them and `test/Artifacts.t.sol` checks it against the build. Changing a setting or `V3Quoter.sol` means
  regenerating the hex.
- greekfi/maker vendors `routes/base.json` and `artifacts/V3Quoter.runtime.hex` into `hedger/vendor/exercise/` with this
  repo's commit in `SOURCE` (maker PR #8, branch `aero-flash`). Change contract or routes here, then re-vendor
  (README, "Consumers").
- Turning on flash funding for the maker's stock markets (`exercise.funding: off` in their market files) is the user's
  call.
- Not deployed yet. One shared deployment: no owner, the caller is the holder. Each holder grants it
  `Perm.EXERCISE` on the factory once (README, "Permissions and approvals").
- The contract holds a standing `Perm.EXERCISE` grant from every holder, so `exerciseFor` must only ever run for the
  `msg.sender` of the open `flashExercise`. Three checks enforce that: the context hash, the pool slot and the lock.
  Don't weaken them, and keep their tests (`rewrittenContext`, `reentered`, `cannotExerciseAnotherHoldersOptions`).

## Gotchas

- Coinbase tokenized stocks are B20 precompiles in the Base node (code `0xef`), so stock Foundry/anvil fail on them
  with `OpcodeNotFound` and `test/fork/` covers WETH, cbBTC and the LSTs only. Test a stock exercise with
  `eth_simulateV1` on Alchemy Base (it runs the real precompiles; README, "Tests"), or try base/base-anvil.
- Send exercises with a low priority fee: the Aerodrome pools charge an MEV tax that grows with it, and `minProfit`
  has to absorb it.
