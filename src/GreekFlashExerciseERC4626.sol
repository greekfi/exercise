// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @dev The slice of Greek (v1.3 / v1.4) the exerciser touches.
interface IGreekOption {
    function receipt() external view returns (address);
    function collateral() external view returns (address);
    function consideration() external view returns (address);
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

interface IERC4626 is IERC20 {
    function asset() external view returns (address);
    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares);
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);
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

/// @title  GreekFlashExerciseERC4626
/// @notice Exercise an ITM Greek option whose collateral is an ERC-4626 vault (e.g. a put backed by
///         sirloinUSDC) without fronting the consideration, using v3-style exact-output flash swaps
///         (Aerodrome Slipstream or Uniswap v3) over one or two pools along
///         `consideration -> [intermediate ->] vault.asset()`.
///         Any holder can call it for their own options after granting it `Perm.EXERCISE` on `factory`.
///         - `keepShares == false`: redeem all `amount` vault shares to `vault.asset()`, repay the pool,
///           and send the remaining `vault.asset()` profit to the caller.
///         - `keepShares == true`: withdraw exactly `pay` of `vault.asset()` from the vault to repay the
///           pool, and send the remaining vault shares to the caller.
contract GreekFlashExerciseERC4626 {
    error Unauthorized();
    error Reentered();
    error UntrustedOption();
    error BadRoute();
    error BadAmount();
    error InvalidVault();
    error AssetMismatch(address vaultAsset, address poolToken);
    error DeadlinePassed();
    error PartialFill();
    error ProfitBelowMin(uint256 profit, uint256 minProfit);
    error TransferFailed();
    error ApproveFailed();

    /// @dev keccak256("GreekFlashExerciseERC4626.pool"): in transient storage, the one pool allowed to call back next.
    uint256 private constant POOL = 0x1d5af24571cef1bb3dbcf857db944b763f94da0c5106e8de25e6452a593e3683;
    /// @dev keccak256("GreekFlashExerciseERC4626.ctx"): in transient storage, the hash of the running call's `Ctx`.
    ///      Nonzero while a call runs, so it is also the reentrancy lock.
    uint256 private constant CTX = 0xbd28e42fb84fc6fad3e0414d5d1b8271cd0285b1ccdc28add51c03eea0db9b40;
    uint160 private constant MIN_SQRT_PRICE = 4295128739;
    uint160 private constant MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970342;

    address public immutable factory;

    struct Ctx {
        address holder;
        address option;
        uint256 amount;
        uint256 strike;
        address[] pools;
        bool keepShares;
        address coll;
        address cons;
        address asset;
    }

    constructor(address factory_) {
        factory = factory_;
    }

    /// @notice Exercise `amount` of the caller's ERC-4626-collateralized `option` through `pools` (1 or 2
    ///         distinct v3-style pools, ordered from `consideration` to `vault.asset()`). Needs
    ///         `Perm.EXERCISE` from the caller on `factory`. Returns the profit, in vault shares if
    ///         `keepShares`, else in `vault.asset()`, sent to the caller.
    function flashExercise(
        address option,
        uint256 amount,
        address[] calldata pools,
        bool keepShares,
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
        if (amount == 0) revert BadAmount();
        if (pools.length == 0 || pools.length > 2 || (pools.length == 2 && pools[0] == pools[1])) revert BadRoute();

        Ctx memory c = _context(option, amount, pools, keepShares);
        bytes memory data = abi.encode(c);
        bytes32 hash = keccak256(data);
        assembly ("memory-safe") {
            tstore(CTX, hash)
        }

        _swap(pools[0], c.cons, c.strike, data);

        address keep = keepShares ? c.coll : c.asset;
        profit = IERC20(keep).balanceOf(address(this));
        if (profit < minProfit) revert ProfitBelowMin(profit, minProfit);
        if (profit != 0) _safeTransfer(keep, msg.sender, profit);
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
        (address payToken, uint256 pay) = _owed(pool, amount0, amount1);

        if (pool != c.pools[c.pools.length - 1]) {
            _swap(c.pools[1], payToken, pay, data);
        } else {
            if (payToken != c.asset) revert AssetMismatch(c.asset, payToken);
            _safeApprove(c.cons, factory, c.strike);
            IGreekOption(c.option).exerciseFor(c.holder, c.amount);
            _safeApprove(c.cons, factory, 0);

            if (c.keepShares) {
                IERC4626(c.coll).withdraw(pay, address(this), address(this));
            } else {
                IERC4626(c.coll).redeem(c.amount, address(this), address(this));
            }
        }
        _safeTransfer(payToken, pool, pay);
    }

    /// @dev Check the option is the factory's and read the ERC-4626 vault's underlying asset and strike.
    function _context(address option, uint256 amount, address[] calldata pools, bool keepShares)
        private
        view
        returns (Ctx memory c)
    {
        IGreekOption o = IGreekOption(option);
        address r = o.receipt();
        if (!IGreekFactory(factory).receipts(r) || IGreekReceipt(r).option() != option) revert UntrustedOption();
        (address coll, address cons) = (o.collateral(), o.consideration());
        address asset = IERC4626(coll).asset();
        if (asset == address(0)) revert InvalidVault();
        uint256 strike = IGreekReceipt(r).toConsideration(amount, true);
        c = Ctx(msg.sender, option, amount, strike, pools, keepShares, coll, cons, asset);
    }

    /// @dev What this pool is owed. A v3 pool is owed exactly one of its two tokens.
    function _owed(address pool, int256 a0, int256 a1) private view returns (address payToken, uint256 pay) {
        bool owes0 = a0 > 0;
        if (owes0 == (a1 > 0)) revert BadRoute();
        payToken = owes0 ? IV3Pool(pool).token0() : IV3Pool(pool).token1();
        pay = uint256(owes0 ? a0 : a1);
    }

    /// @dev Exact output buys `amt` of `token` on `pool`. Reverts unless `pool` trades `token` and fills all of `amt`.
    function _swap(address pool, address token, uint256 amt, bytes memory data) private {
        if (amt == 0 || amt > uint256(type(int256).max)) revert BadAmount();
        bool is0 = token == IV3Pool(pool).token0();
        if (!is0 && token != IV3Pool(pool).token1()) revert BadRoute();
        bool zeroForOne = !is0;
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 spec = -int256(amt); // v3: < 0 is exact output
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

    function _safeTransfer(address token, address to, uint256 value) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.transfer, (to, value)));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _safeApprove(address token, address spender, uint256 value) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.approve, (spender, value)));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert ApproveFailed();
    }
}
