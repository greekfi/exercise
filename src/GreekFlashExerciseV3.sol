// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @dev The slice of Greek v1.3 the exerciser touches.
interface IGreekOption {
    function receipt() external view returns (address);
    function collateral() external view returns (address);
    function consideration() external view returns (address);
    function isPut() external view returns (bool);
    /// Burns `amount` of `holder`'s longs, pulls `toConsideration(amount, true)` from the caller through the
    /// FACTORY and pays the caller `amount` collateral. The caller needs `Perm.EXERCISE` from `holder`.
    function exerciseFor(address holder, uint256 amount) external returns (uint256);
}

interface IGreekReceipt {
    function option() external view returns (address);
    function toConsideration(uint256 amount, bool roundUp) external view returns (uint256);
}

interface IGreekFactory {
    function receipts(address receipt) external view returns (bool);
}

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

/// @dev Uniswap v3 pool interface, which Aerodrome Slipstream keeps (and calls `uniswapV3SwapCallback`).
interface IV3Pool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

/// @title  GreekFlashExerciseV3
/// @notice Exercise an ITM Greek option without fronting the strike, with v3-style flash swaps (Aerodrome
///         Slipstream, or Uniswap v3) over one or two pools ordered from the underlying to USDC. Any holder
///         can call it for their own options after granting it `Perm.EXERCISE` on the Greek factory. The
///         pool pays out first and calls back; the exercise runs in the innermost callback, then each pool
///         is paid.
///         call  sell `amount` underlying, exact input: get USDC, exercise (pay the strike, get the
///               underlying), pay the pool the underlying.
///         put   buy the strike's underlying, exact output: get it, exercise (pay it, get USDC), pay the
///               pool the USDC.
///         With two pools the first pool's callback swaps on the second (LST -> WETH -> USDC). Every swap
///         must fill in full. The USDC left over is the profit, sent to the caller; it must reach
///         `minProfit`.
contract GreekFlashExerciseV3 {
    error Unauthorized();
    error Reentered();
    error UntrustedOption();
    error BadRoute();
    error DeadlinePassed();
    error PartialFill();
    error ProfitBelowMin(uint256 profit, uint256 minProfit);

    /// @dev keccak256("GreekFlashExerciser.pool"): in transient storage, the one pool allowed to call back next.
    uint256 private constant POOL = 0xdac599ed9f560e4599faff6ea59e8319a19ce3712ddcb36ca4679701ef147fde;
    /// @dev keccak256("GreekFlashExerciser.ctx"): in transient storage, the hash of the running call's `Ctx`.
    ///      Nonzero while a call runs, so it is also the reentrancy lock.
    uint256 private constant CTX = 0x7208e5fa232b07904124ffa25d4c1a481f866d6c22733b3ee27745296f2fc043;
    uint160 private constant MIN_SQRT_PRICE = 4295128739;
    uint160 private constant MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970342;

    address public immutable factory;

    struct Ctx {
        address holder;
        address option;
        uint256 amount;
        uint256 strike;
        address[] pools;
        bool put;
        address stable; // what the profit is counted in: USDC
        address underlying; // the asset the first pool trades
    }

    constructor(address factory_) {
        factory = factory_;
    }

    /// @notice Exercise `amount` of the caller's `option` through `pools` (1 or 2, the underlying's pool
    ///         first). Needs `Perm.EXERCISE` from the caller on the factory. Returns the USDC profit sent to
    ///         the caller.
    function flashExercise(
        address option,
        uint256 amount,
        address[] calldata pools,
        uint256 minProfit,
        uint256 deadline
    ) external returns (uint256 profit) {
        bytes32 running;
        assembly ("memory-safe") {
            running := tload(CTX)
        }
        if (running != 0) revert Reentered();
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > deadline) revert DeadlinePassed();
        if (pools.length == 0 || pools.length > 2 || (pools.length == 2 && pools[0] == pools[1])) revert BadRoute();
        Ctx memory c = _context(option, amount, pools);
        bytes memory data = abi.encode(c);
        bytes32 hash = keccak256(data);
        assembly ("memory-safe") {
            tstore(CTX, hash)
        }

        // call: sell `amount` underlying exact in; put: buy `strike` underlying exact out
        _swap(pools[0], c.put, c.underlying, c.put ? c.strike : amount, data);

        profit = IERC20(c.stable).balanceOf(address(this));
        if (profit < minProfit) revert ProfitBelowMin(profit, minProfit);
        if (profit != 0) require(IERC20(c.stable).transfer(msg.sender, profit));
        assembly ("memory-safe") {
            tstore(CTX, 0)
        }
    }

    /// @notice Called by the pool `_swap` just called, after it paid out. Positive deltas are owed to it.
    ///         `data` must be the context `flashExercise` committed to, so a pool can't change whose
    ///         options are exercised.
    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata data) external {
        address pool;
        bytes32 hash;
        assembly ("memory-safe") {
            pool := tload(POOL)
            tstore(POOL, 0)
            hash := tload(CTX)
        }
        if (msg.sender != pool || pool == address(0) || keccak256(data) != hash) revert Unauthorized();
        Ctx memory c = abi.decode(data, (Ctx));
        (address payToken, uint256 pay, address next, uint256 nextAmt) = _legs(pool, amount0, amount1, c.put);

        if (pool != c.pools[c.pools.length - 1]) {
            _swap(c.pools[1], c.put, next, nextAmt, data);
        } else {
            address cons = c.put ? c.underlying : c.stable;
            IERC20(cons).approve(factory, c.strike);
            IGreekOption(c.option).exerciseFor(c.holder, c.amount);
            IERC20(cons).approve(factory, 0);
        }
        require(IERC20(payToken).transfer(pool, pay));
    }

    /// @dev Check the option is the factory's and read what the swaps need. Exercise pays the consideration
    ///      and returns the collateral, so USDC is the consideration of a call and the collateral of a put.
    ///      The factory lists only receipts it deployed, and a receipt's option is fixed at creation.
    function _context(address option, uint256 amount, address[] calldata pools) private view returns (Ctx memory c) {
        IGreekOption o = IGreekOption(option);
        address r = o.receipt();
        if (!IGreekFactory(factory).receipts(r) || IGreekReceipt(r).option() != option) revert UntrustedOption();
        bool put = o.isPut();
        (address coll, address cons) = (o.collateral(), o.consideration());
        uint256 strike = IGreekReceipt(r).toConsideration(amount, true);
        c = Ctx(msg.sender, option, amount, strike, pools, put, put ? coll : cons, put ? cons : coll);
    }

    /// @dev What this pool is owed, and what the next hop trades: a call sells what this pool paid out,
    ///      a put buys what this pool is owed. A v3 pool is owed exactly one of its two tokens.
    function _legs(address pool, int256 a0, int256 a1, bool put)
        private
        view
        returns (address payToken, uint256 pay, address next, uint256 nextAmt)
    {
        bool owes0 = a0 > 0;
        if (owes0 == (a1 > 0)) revert BadRoute();
        payToken = owes0 ? IV3Pool(pool).token0() : IV3Pool(pool).token1();
        pay = uint256(owes0 ? a0 : a1);
        if (put) return (payToken, pay, payToken, pay);
        next = owes0 ? IV3Pool(pool).token1() : IV3Pool(pool).token0();
        nextAmt = uint256(-(owes0 ? a1 : a0));
    }

    /// @dev A call sells `amt` of `token` on `pool` (exact input); a put buys `amt` of it (exact output).
    ///      Reverts unless the pool fills all of `amt`.
    function _swap(address pool, bool put, address token, uint256 amt, bytes memory data) private {
        bool is0 = token == IV3Pool(pool).token0();
        bool zeroForOne = is0 != put;
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 spec = put ? -int256(amt) : int256(amt); // v3: > 0 is exact input
        assembly ("memory-safe") {
            tstore(POOL, pool)
        }
        (int256 a0, int256 a1) = IV3Pool(pool)
            .swap(address(this), zeroForOne, spec, zeroForOne ? MIN_SQRT_PRICE + 1 : MAX_SQRT_PRICE - 1, data);
        assembly ("memory-safe") {
            tstore(POOL, 0)
        }
        if ((is0 ? a0 : a1) != spec) revert PartialFill();
    }
}
