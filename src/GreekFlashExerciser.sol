// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @dev The slice of Greek v1.3 / v2.0 the exerciser touches.
interface IGreekOption {
    function factory() external view returns (address);
    function receipt() external view returns (address);
    function collateral() external view returns (address);
    function consideration() external view returns (address);
    function isPut() external view returns (bool);
    /// Burns `amount` longs, pulls `toConsideration(amount, true)` through the FACTORY, pays `amount` collateral.
    function exercise(uint256 amount) external;
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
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

/// @title  GreekFlashExerciser
/// @notice Exercise an ITM Greek option without fronting the strike, with v3-style flash swaps (Aerodrome
///         Slipstream, or Uniswap v3) over one or two pools ordered from the underlying to USDC. The pool
///         pays out first and calls back; the exercise runs in the innermost callback, then each pool is paid.
///         call  sell `amount` underlying, exact input: get USDC, exercise (pay the strike, get the
///               underlying), pay the pool the underlying.
///         put   buy the strike's underlying, exact output: get it, exercise (pay it, get USDC), pay the
///               pool the USDC.
///         With two pools the first pool's callback swaps on the second (LST -> WETH -> USDC). The USDC
///         left over is the profit, swept to the owner; it must reach `minProfit`.
contract GreekFlashExerciser {
    error Unauthorized();
    error UntrustedOption();
    error BadRoute();
    error DeadlinePassed();
    error ProfitBelowMin(uint256 profit, uint256 minProfit);

    /// @dev keccak256("GreekFlashExerciser.pool"): in transient storage, the one pool allowed to call back next.
    uint256 private constant POOL = 0xdac599ed9f560e4599faff6ea59e8319a19ce3712ddcb36ca4679701ef147fde;
    uint160 private constant MIN_SQRT_PRICE = 4295128739;
    uint160 private constant MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970342;

    address public immutable owner;
    address public immutable factory0;
    address public immutable factory1; // optional second trusted factory, or zero

    struct Ctx {
        address option;
        address factory;
        uint256 amount;
        uint256 strike;
        address[] pools;
        bool put;
        address stable; // what the profit is counted in: USDC
        address underlying; // the asset the first pool trades
    }

    constructor(address owner_, address factory0_, address factory1_) {
        (owner, factory0, factory1) = (owner_, factory0_, factory1_);
    }

    /// @notice Exercise `amount` of `option` through `pools` (1 or 2, the underlying's pool first). Needs
    ///         `option.approve(this, amount)` from the owner. Returns the USDC profit sent to the owner.
    function flashExercise(
        address option,
        uint256 amount,
        address[] calldata pools,
        uint256 minProfit,
        uint256 deadline
    ) external returns (uint256 profit) {
        if (msg.sender != owner) revert Unauthorized();
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > deadline) revert DeadlinePassed();
        if (pools.length == 0 || pools.length > 2) revert BadRoute();
        Ctx memory c = _context(option, amount, pools);
        require(IGreekOption(option).transferFrom(owner, address(this), amount));

        // call: sell `amount` underlying exact in; put: buy `strike` underlying exact out
        _swap(c, 0, c.underlying, c.put ? c.strike : amount);

        profit = _sweep(c.stable);
        _sweep(c.underlying); // nonzero only on a partial fill
        if (pools.length == 2) _sweep(_other(pools[0], c.underlying));
        if (profit < minProfit) revert ProfitBelowMin(profit, minProfit);
    }

    /// @notice Called by the pool `_swap` just called, after it paid out. Positive deltas are owed to it.
    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata data) external {
        address pool;
        assembly ("memory-safe") {
            pool := tload(POOL)
            tstore(POOL, 0)
        }
        if (msg.sender != pool || pool == address(0)) revert Unauthorized();
        (Ctx memory c, uint256 hop) = abi.decode(data, (Ctx, uint256));
        (address payToken, uint256 pay, address next, uint256 nextAmt) = _legs(pool, amount0, amount1, c.put);

        if (hop + 1 < c.pools.length) {
            _swap(c, hop + 1, next, nextAmt);
        } else {
            address cons = c.put ? c.underlying : c.stable;
            IERC20(cons).approve(c.factory, c.strike);
            IGreekOption(c.option).exercise(c.amount);
            IERC20(cons).approve(c.factory, 0);
        }
        require(IERC20(payToken).transfer(pool, pay));
    }

    /// @dev Check the option is Greek's and read what the swaps need. Exercise pays the consideration and
    ///      returns the collateral, so USDC is the consideration of a call and the collateral of a put.
    function _context(address option, uint256 amount, address[] calldata pools) private view returns (Ctx memory c) {
        IGreekOption o = IGreekOption(option);
        address f = o.factory();
        address r = o.receipt();
        if (f == address(0) || (f != factory0 && f != factory1) || !IGreekFactory(f).receipts(r)) {
            revert UntrustedOption();
        }
        if (IGreekReceipt(r).option() != option) revert UntrustedOption();
        bool put = o.isPut();
        (address coll, address cons) = (o.collateral(), o.consideration());
        uint256 strike = IGreekReceipt(r).toConsideration(amount, true);
        c = Ctx(option, f, amount, strike, pools, put, put ? coll : cons, put ? cons : coll);
    }

    /// @dev What this pool is owed, and what the next hop trades: a call sells what this pool paid out,
    ///      a put buys what this pool is owed.
    function _legs(address pool, int256 a0, int256 a1, bool put)
        private
        view
        returns (address payToken, uint256 pay, address next, uint256 nextAmt)
    {
        bool owes0 = a0 > 0;
        payToken = owes0 ? IV3Pool(pool).token0() : IV3Pool(pool).token1();
        pay = uint256(owes0 ? a0 : a1);
        if (put) return (payToken, pay, payToken, pay);
        next = owes0 ? IV3Pool(pool).token1() : IV3Pool(pool).token0();
        nextAmt = uint256(-(owes0 ? a1 : a0));
    }

    /// @dev A call sells `amt` of `token` on `pools[hop]` (exact input); a put buys `amt` of it (exact output).
    function _swap(Ctx memory c, uint256 hop, address token, uint256 amt) private {
        address pool = c.pools[hop];
        bool zeroForOne = (token == IV3Pool(pool).token0()) != c.put;
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 spec = c.put ? -int256(amt) : int256(amt); // v3: > 0 is exact input
        assembly ("memory-safe") {
            tstore(POOL, pool)
        }
        IV3Pool(pool)
            .swap(
                address(this),
                zeroForOne,
                spec,
                zeroForOne ? MIN_SQRT_PRICE + 1 : MAX_SQRT_PRICE - 1,
                abi.encode(c, hop)
            );
    }

    function _other(address pool, address token) private view returns (address) {
        address t0 = IV3Pool(pool).token0();
        return t0 == token ? IV3Pool(pool).token1() : t0;
    }

    function _sweep(address token) private returns (uint256 bal) {
        bal = IERC20(token).balanceOf(address(this));
        if (bal != 0) require(IERC20(token).transfer(owner, bal));
    }
}
