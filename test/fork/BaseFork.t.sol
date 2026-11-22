// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {GreekFlashExerciser} from "../../src/GreekFlashExerciser.sol";
import {V3Quoter} from "../../src/V3Quoter.sol";

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function allowance(address, address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

/// greekfi/contracts c7200d4 (v1.3)
interface IGreekFactoryV13 {
    struct CreateParams {
        address collateral;
        address consideration;
        uint40 expirationDate;
        uint256 strike;
        bool isPut;
        bool isEuro;
        uint40 windowSeconds;
    }

    function createOption(CreateParams calldata p) external returns (address);
}

interface IGreekOptionV13 is IERC20 {
    error InvalidExercise();
    error ExerciseWindowClosed();

    function mint(uint256 amount) external;
    function receipt() external view returns (address);
}

interface IReceiptV13 {
    function toConsideration(uint256 amount, bool roundUp) external view returns (uint256);
}

/// End to end on a Base mainnet fork through Alchemy, against real Aerodrome Slipstream pools (factory
/// 0x9CB2…7a76) and the real Greek v1.3 factory. Skips itself when ALCHEMY_API_KEY is unset.
///
///   forge test --match-path 'test/fork/*' -vv
///
/// Coinbase tokenized stocks (NVDAc, …) can't be forked: their code is the single byte 0xef and the
/// Base node implements them natively. Their pools use the same callback, checked by eth_call.
contract BaseForkTest is Test {
    // Pinned so the fork is reproducible and cacheable (2026-11-22, Saturday).
    uint256 constant FORK_BLOCK = 60_625_000;

    address constant FACTORY_V13 = 0x9999999999906A9a5B3CFB1151Ac6812B3042191;
    address constant FACTORY_V20 = 0x9999999999995aa18A8944e311ce792a9b90A8b1;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant CBETH = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;
    address constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address constant WEETH = 0x04C0599Ae5A44757c0af6F9eC3b93da8976c150A;
    address constant WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;

    // Aerodrome Slipstream 0x9CB2 pools; the same addresses go in markets/base/*.json.
    address constant WETH_USDC = 0x4A7af46bC8aBc00048c6c7920a1488DAF568366c; // ts 50
    address constant CBBTC_USDC = 0x784E539F15Ca2D19449a6311c5dAb6cF37d8f1ba; // ts 100
    address constant CBETH_WETH = 0x03bf20662F76312aEc31EF28d4a024E1ECa108Af; // ts 1
    address constant WEETH_WETH = 0x9cd20a2E22106764fFf15d8A62365416279D36a6; // ts 1
    address constant WSTETH_WETH = 0x7f5964d8130D4F0c2ed9e7A4d6516bDdC218ce95; // ts 1

    // The maker's real cbETH C2067 (expiry 2026-11-27 20:00Z, 1h window); OTM at the fork block.
    address constant MAKER = 0x9Ed69B738C0247B09F22d3AdeFA0F609103a7E65;
    address constant CBETH_C2067 = 0xE8D8CeEbabC2ddDDb2187e13e68efAd6ecC62A28;
    uint256 constant CBETH_C2067_EXPIRY = 1795809600;

    GreekFlashExerciser ex;
    V3Quoter q;
    address owner = makeAddr("owner");
    address writer = makeAddr("writer");
    uint40 expiry;

    function setUp() public {
        if (bytes(vm.envOr("ALCHEMY_API_KEY", string(""))).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork("base", FORK_BLOCK);
        ex = new GreekFlashExerciser(owner, FACTORY_V13, FACTORY_V20);
        q = new V3Quoter();
        expiry = uint40(block.timestamp + 1 days);
    }

    // ---------------------------------------------------------------- calls

    function test_fork_wethCall_onePool() public {
        _call(WETH, 1200e18, 2e18, _one(WETH_USDC));
    }

    function test_fork_cbBtcCall_8decimals() public {
        _call(CBBTC, 50_000e18, 0.05e8, _one(CBBTC_USDC));
    }

    function test_fork_cbEthCall_twoPools() public {
        _call(CBETH, 1500e18, 1e18, _two(CBETH_WETH, WETH_USDC));
    }

    function test_fork_weEthCall_twoPools() public {
        _call(WEETH, 1500e18, 1e18, _two(WEETH_WETH, WETH_USDC));
    }

    function test_fork_wstEthCall_twoPools() public {
        _call(WSTETH, 1700e18, 1e18, _two(WSTETH_WETH, WETH_USDC));
    }

    // ---------------------------------------------------------------- puts

    function test_fork_wethPut_onePool() public {
        _put(WETH, 2500e18, 5000e6, _one(WETH_USDC)); // delivers 2 WETH
    }

    function test_fork_cbBtcPut_8decimals() public {
        _put(CBBTC, 70_000e18, 3500e6, _one(CBBTC_USDC)); // delivers 0.05 cbBTC
    }

    function test_fork_cbEthPut_twoPools() public {
        _put(CBETH, 2500e18, 2500e6, _two(CBETH_WETH, WETH_USDC)); // delivers 1 cbETH
    }

    function test_fork_weEthPut_twoPools() public {
        _put(WEETH, 2500e18, 2500e6, _two(WEETH_WETH, WETH_USDC));
    }

    // ---------------------------------------------------------------- reverts

    function test_fork_realHeldOption_otmReverts() public {
        // The maker's real cbETH C2067, handed to the test owner. cbETH < 2067 at the fork: no profit.
        uint256 held = IERC20(CBETH_C2067).balanceOf(MAKER);
        assertGt(held, 0);
        vm.prank(MAKER);
        IERC20(CBETH_C2067).transfer(owner, held);
        address[] memory path = _two(CBETH_WETH, WETH_USDC);

        // before expiry: the option's own window check
        _approve(CBETH_C2067, held);
        vm.prank(owner);
        vm.expectRevert(IGreekOptionV13.InvalidExercise.selector);
        ex.flashExercise(CBETH_C2067, held, path, 0, block.timestamp);

        // in the window: exercisable, but the sale does not cover the strike
        vm.warp(CBETH_C2067_EXPIRY + 300);
        vm.prank(owner);
        vm.expectRevert();
        ex.flashExercise(CBETH_C2067, held, path, 0, block.timestamp);

        // after the deadline
        vm.warp(CBETH_C2067_EXPIRY + 3601);
        vm.prank(owner);
        vm.expectRevert(IGreekOptionV13.ExerciseWindowClosed.selector);
        ex.flashExercise(CBETH_C2067, held, path, 0, block.timestamp);
        assertEq(IERC20(CBETH_C2067).balanceOf(owner), held, "owner keeps the options on every revert");
    }

    function test_fork_minProfit_wrongCaller_spoof_deadline() public {
        address opt = _write(WETH, USDC, 1200e18, false, 2e18);
        vm.warp(expiry + 300);
        address[] memory path = _one(WETH_USDC);
        (uint256 usdcOut,) = q.quote(WETH_USDC, WETH, int256(2e18));
        uint256 profit = usdcOut - 2400e6;
        _approve(opt, 2e18);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(GreekFlashExerciser.ProfitBelowMin.selector, profit, profit + 1));
        ex.flashExercise(opt, 2e18, path, profit + 1, block.timestamp);

        vm.prank(writer);
        vm.expectRevert(GreekFlashExerciser.Unauthorized.selector);
        ex.flashExercise(opt, 2e18, path, 0, block.timestamp);

        // the real pool, outside our call
        vm.prank(WETH_USDC);
        vm.expectRevert(GreekFlashExerciser.Unauthorized.selector);
        ex.uniswapV3SwapCallback(1, -1, "");

        vm.prank(owner);
        vm.expectRevert(GreekFlashExerciser.DeadlinePassed.selector);
        ex.flashExercise(opt, 2e18, path, 0, block.timestamp - 1);
    }

    // ---------------------------------------------------------------- helpers

    /// A call of `amount` at strike `k` (USDC per unit, 1e18): sell `amount` along `path`, pay the strike.
    /// Profit must equal the quoted sale less the strike, to the unit.
    function _call(address coll, uint256 k, uint256 amount, address[] memory path) internal {
        address opt = _write(coll, USDC, k, false, amount);
        vm.warp(expiry + 300);
        uint256 strike = IReceiptV13(IGreekOptionV13(opt).receipt()).toConsideration(amount, true);
        uint256 out = amount;
        address tin = coll;
        for (uint256 i; i < path.length; ++i) {
            (out,) = q.quote(path[i], tin, int256(out));
            tin = i == 0 && path.length == 2 ? WETH : tin;
        }
        uint256 profit = _run(opt, amount, path, out - strike);
        assertEq(profit, out - strike, "profit is the quoted sale less the strike");
        _assertClean(opt, coll);
    }

    /// A put on `amount` USDC at strike `k`: buy the strike's underlying along `path` (exact output),
    /// deliver it, keep the USDC. Profit must equal `amount` less the quoted cost, to the unit.
    function _put(address underlying, uint256 k, uint256 amount, address[] memory path) internal {
        address opt = _write(USDC, underlying, uint256(1e36) / k, true, amount);
        vm.warp(expiry + 300);
        uint256 need = IReceiptV13(IGreekOptionV13(opt).receipt()).toConsideration(amount, true);
        // walk from the underlying: each pool is owed what the next one must deliver
        uint256 owed = need;
        address tout = underlying;
        for (uint256 i; i < path.length; ++i) {
            address tin = i + 1 < path.length ? WETH : USDC;
            (, owed) = q.quote(path[i], tin, -int256(owed));
            tout = tin;
        }
        uint256 profit = _run(opt, amount, path, amount - owed);
        assertEq(profit, amount - owed, "profit is the put's USDC less the quoted cost");
        _assertClean(opt, underlying);
    }

    /// Create a European option on the real factory and give `owner` `amount` longs, written by `writer`.
    function _write(address coll, address cons, uint256 strike, bool isPut, uint256 amount)
        internal
        returns (address opt)
    {
        opt = IGreekFactoryV13(FACTORY_V13)
            .createOption(IGreekFactoryV13.CreateParams(coll, cons, expiry, strike, isPut, true, 3600));
        deal(coll, writer, amount);
        vm.startPrank(writer);
        IERC20(coll).approve(FACTORY_V13, amount);
        IGreekOptionV13(opt).mint(amount);
        IERC20(opt).transfer(owner, amount);
        vm.stopPrank();
        assertEq(IERC20(opt).balanceOf(owner), amount);
    }

    function _one(address a) internal pure returns (address[] memory p) {
        p = new address[](1);
        p[0] = a;
    }

    function _two(address a, address b) internal pure returns (address[] memory p) {
        p = new address[](2);
        (p[0], p[1]) = (a, b);
    }

    function _approve(address opt, uint256 amount) internal {
        vm.prank(owner);
        IERC20(opt).approve(address(ex), amount);
    }

    function _run(address opt, uint256 amount, address[] memory path, uint256 minProfit)
        internal
        returns (uint256 profit)
    {
        _approve(opt, amount);
        uint256 before = IERC20(USDC).balanceOf(owner);
        vm.prank(owner);
        uint256 g = gasleft();
        profit = ex.flashExercise(opt, amount, path, minProfit, block.timestamp + 120);
        emit log_named_uint("flashExercise gas", g - gasleft());
        assertEq(IERC20(USDC).balanceOf(owner) - before, profit, "owner received the profit");
        emit log_named_decimal_uint("profit (USDC)", profit, 6);
        assertEq(IERC20(opt).balanceOf(owner), 0, "owner's options exercised");
    }

    function _assertClean(address opt, address underlying) internal view {
        address e = address(ex);
        assertEq(IERC20(USDC).balanceOf(e), 0, "usdc left");
        assertEq(IERC20(WETH).balanceOf(e), 0, "weth left");
        assertEq(IERC20(underlying).balanceOf(e), 0, "underlying left");
        assertEq(IERC20(underlying).balanceOf(owner), 0, "nothing unsold came back");
        assertEq(IERC20(opt).balanceOf(e), 0, "options left");
        assertEq(IERC20(opt).allowance(owner, e), 0, "option allowance left");
        assertEq(IERC20(USDC).allowance(e, FACTORY_V13), 0, "usdc allowance left");
        assertEq(IERC20(underlying).allowance(e, FACTORY_V13), 0, "underlying allowance left");
    }
}
