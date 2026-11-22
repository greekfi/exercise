// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {GreekFlashExerciser} from "../src/GreekFlashExerciser.sol";
import {MockERC20, MockGreekFactory, MockOption, MockReceipt, MockV3Pool} from "./mocks/Mocks.sol";

/// Unit tests against fixed-price v3-style mock pools, with mock Greek options.
contract GreekFlashExerciserTest is Test {
    MockERC20 usdc;
    MockERC20 weth;
    MockERC20 wbtc; // 8 decimals
    MockERC20 lst; // 18 decimals, priced in WETH (cbETH-like)
    MockGreekFactory factory;
    GreekFlashExerciser ex;

    address owner = makeAddr("owner");
    address writer = makeAddr("writer");
    address attacker = makeAddr("attacker");

    uint256 constant EXPIRY = 1_800_000_000;
    uint256 constant WINDOW = 3600;

    // Every pair in both token orders, so both swap directions are exercised.
    MockV3Pool btcUsdc; // token0 WBTC, 60,000 USDC, 0.05%
    MockV3Pool usdcBtc; // token0 USDC, same price
    MockV3Pool lstWeth; // token0 LST, 1.1 WETH, 0.01%
    MockV3Pool wethLst; // token0 WETH, same price
    MockV3Pool wethUsdc; // token0 WETH, 2,000 USDC, 0.05%
    MockV3Pool usdcWeth; // token0 USDC, same price

    function setUp() public {
        vm.warp(EXPIRY - 1 days);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        wbtc = new MockERC20("Wrapped BTC", "WBTC", 8);
        lst = new MockERC20("Liquid staked ETH", "LST", 18);
        factory = new MockGreekFactory();
        ex = new GreekFlashExerciser(owner, address(factory), address(0));

        btcUsdc = _pool(wbtc, usdc, 600, 1, 500); // 1e8 raw WBTC -> 60,000e6 raw USDC
        usdcBtc = _pool(usdc, wbtc, 1, 600, 500);
        lstWeth = _pool(lst, weth, 11, 10, 100);
        wethLst = _pool(weth, lst, 10, 11, 100);
        wethUsdc = _pool(weth, usdc, 2, 1e9, 500); // 1e18 raw WETH -> 2,000e6 raw USDC
        usdcWeth = _pool(usdc, weth, 1e9, 2, 500);
    }

    // ---------------------------------------------------------------- happy paths

    function test_call_onePool() public {
        // 0.1 BTC call K=50,000: sell 0.1 BTC for 6,000 less 0.05%, pay 5,000
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        assertEq(_run(opt, 0.1e8, _one(btcUsdc), 0), 997e6);
        _assertClean(opt);
    }

    function test_call_onePool_underlyingIsToken1() public {
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        assertEq(_run(opt, 0.1e8, _one(usdcBtc), 0), 997e6);
        _assertClean(opt);
    }

    function test_put_onePool() public {
        // BTC put K=70,000 (stored 1e36/K): 7,000 USDC of puts delivers 0.1 BTC, bought for 6,000 / 0.9995
        MockOption opt = _option(usdc, wbtc, _inv(70_000e18), true, 7000e6);
        assertApproxEqAbs(_run(opt, 7000e6, _one(btcUsdc), 0), 7000e6 - 6003_001_501, 1);
        _assertClean(opt);
    }

    function test_put_onePool_underlyingIsToken0OfFlipped() public {
        MockOption opt = _option(usdc, wbtc, _inv(70_000e18), true, 7000e6);
        assertApproxEqAbs(_run(opt, 7000e6, _one(usdcBtc), 0), 7000e6 - 6003_001_501, 1);
        _assertClean(opt);
    }

    function test_call_twoPools_lstThroughWeth() public {
        // 1 LST call K=2,000: 1 LST -> 1.1 * 0.9999 WETH -> * 2,000 * 0.9995 USDC
        MockOption opt = _option(lst, usdc, 2000e18, false, 1e18);
        uint256 expected = uint256(1.1e18 * 9999 / 10_000) * 9995 / 10_000 * 2 / 1e9 - 2000e6;
        assertApproxEqAbs(_run(opt, 1e18, _two(lstWeth, wethUsdc), 0), expected, 1);
        _assertClean(opt);
    }

    function test_call_twoPools_flippedOrders() public {
        MockOption opt = _option(lst, usdc, 2000e18, false, 1e18);
        uint256 expected = uint256(1.1e18 * 9999 / 10_000) * 9995 / 10_000 * 2 / 1e9 - 2000e6;
        assertApproxEqAbs(_run(opt, 1e18, _two(wethLst, usdcWeth), 0), expected, 1);
        _assertClean(opt);
    }

    function test_put_twoPools_buysLstThroughWeth() public {
        // LST put K=2,400: 2,400 USDC of puts delivers 1 LST, bought with 1.1/0.9999 WETH, bought with USDC
        MockOption opt = _option(usdc, lst, _inv(2400e18), true, 2400e6);
        uint256 profit = _run(opt, 2400e6, _two(lstWeth, wethUsdc), 0);
        assertApproxEqAbs(profit, 2400e6 - uint256(2200e6) * 1e8 / (9999 * 9995), 2);
        _assertClean(opt);
    }

    function test_put_twoPools_flippedOrders() public {
        MockOption opt = _option(usdc, lst, _inv(2400e18), true, 2400e6);
        uint256 a = _run(opt, 2400e6, _two(wethLst, usdcWeth), 0);
        MockOption opt2 = _option(usdc, lst, _inv(2400e18), true, 2400e6);
        assertEq(_run(opt2, 2400e6, _two(lstWeth, wethUsdc), 0), a, "same route, other token order");
        _assertClean(opt2);
    }

    function test_partialAmount_leavesRestWithOwner() public {
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.3e8);
        _run(opt, 0.1e8, _one(btcUsdc), 0);
        assertEq(opt.balanceOf(owner), 0.2e8);
        _assertClean(opt);
    }

    function test_partialFill_sweepsUnsoldUnderlying() public {
        // The pool can pay out only 5,500 USDC: it takes less WBTC, the strike is still covered, the
        // unsold WBTC goes to the owner.
        btcUsdc.setMaxOut(5500e6);
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        assertEq(_run(opt, 0.1e8, _one(btcUsdc), 0), 500e6);
        assertGt(wbtc.balanceOf(owner), 0, "unsold underlying swept to the owner");
        _assertClean(opt);
    }

    function test_partialFill_twoPools_sweepsIntermediate() public {
        // The second pool fills only part of the WETH: the strike is still covered, the WETH comes back.
        wethUsdc.setMaxOut(2100e6);
        MockOption opt = _option(lst, usdc, 2000e18, false, 1e18);
        assertEq(_run(opt, 1e18, _two(lstWeth, wethUsdc), 0), 100e6);
        assertGt(weth.balanceOf(owner), 0, "unsold WETH swept to the owner");
        _assertClean(opt);
    }

    function testFuzz_call_profitMatchesOwnerDelta(uint256 amount, uint256 strike, bool twoPools) public {
        amount = bound(amount, 1e12, 10e18);
        strike = bound(strike, 100e18, 2100e18);
        MockOption opt = _option(lst, usdc, strike, false, amount);
        _run(opt, amount, twoPools ? _two(lstWeth, wethUsdc) : _two(wethLst, usdcWeth), 0);
        _assertClean(opt);
    }

    function testFuzz_put_profitMatchesOwnerDelta(uint256 amount, uint256 k) public {
        amount = bound(amount, 1e6, 1_000_000e6);
        k = bound(k, 2300e18, 10_000e18);
        MockOption opt = _option(usdc, lst, _inv(k), true, amount);
        _run(opt, amount, _two(lstWeth, wethUsdc), 0);
        _assertClean(opt);
    }

    // ---------------------------------------------------------------- reverts

    function test_revert_minProfit() public {
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        _approve(opt, 0.1e8);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(GreekFlashExerciser.ProfitBelowMin.selector, 997e6, 997e6 + 1));
        ex.flashExercise(address(opt), 0.1e8, _one(btcUsdc), 997e6 + 1, block.timestamp);
    }

    function test_revert_callOutOfTheMoney() public {
        // K=61,000 > 60,000 * 0.9995: the sale doesn't cover the strike, so the exercise can't pay it
        MockOption opt = _option(wbtc, usdc, 61_000e18, false, 0.1e8);
        _approve(opt, 0.1e8);
        vm.prank(owner);
        vm.expectRevert();
        ex.flashExercise(address(opt), 0.1e8, _one(btcUsdc), 0, block.timestamp);
        assertEq(opt.balanceOf(owner), 0.1e8);
    }

    function test_revert_putOutOfTheMoney() public {
        // K=59,000: the BTC costs more than the put pays, so the pool can't be paid
        MockOption opt = _option(usdc, wbtc, _inv(59_000e18), true, 5900e6);
        _approve(opt, 5900e6);
        vm.prank(owner);
        vm.expectRevert();
        ex.flashExercise(address(opt), 5900e6, _one(btcUsdc), 0, block.timestamp);
        assertEq(opt.balanceOf(owner), 5900e6);
    }

    function test_revert_wrongCaller() public {
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        vm.prank(attacker);
        vm.expectRevert(GreekFlashExerciser.Unauthorized.selector);
        ex.flashExercise(address(opt), 0.1e8, _one(btcUsdc), 0, block.timestamp);
    }

    function test_revert_callbackSpoof_directCall() public {
        vm.prank(attacker);
        vm.expectRevert(GreekFlashExerciser.Unauthorized.selector);
        ex.uniswapV3SwapCallback(1, -1, "");
    }

    function test_revert_callbackSpoof_fromRealPoolOutsideOurCall() public {
        vm.prank(address(btcUsdc));
        vm.expectRevert(GreekFlashExerciser.Unauthorized.selector);
        ex.uniswapV3SwapCallback(1, -1, "");
    }

    function test_revert_callbackSpoof_strayCallerDuringOurCall() public {
        // While our swap is open, a contract other than the pool calls back: refused.
        StrayCallerPool bad = new StrayCallerPool(address(wbtc), address(usdc));
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        _approve(opt, 0.1e8);
        vm.prank(owner);
        vm.expectRevert(GreekFlashExerciser.Unauthorized.selector);
        ex.flashExercise(address(opt), 0.1e8, _one(MockV3Pool(address(bad))), 0, block.timestamp);
    }

    function test_revert_callbackReplay_samePoolTwice() public {
        // The right pool calls back a second time after a good swap: the slot was cleared on first use.
        btcUsdc.setReplay(true);
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        _approve(opt, 0.1e8);
        vm.prank(owner);
        vm.expectRevert(GreekFlashExerciser.Unauthorized.selector);
        ex.flashExercise(address(opt), 0.1e8, _one(btcUsdc), 0, block.timestamp);
    }

    function test_revert_deadline() public {
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        _approve(opt, 0.1e8);
        vm.prank(owner);
        vm.expectRevert(GreekFlashExerciser.DeadlinePassed.selector);
        ex.flashExercise(address(opt), 0.1e8, _one(btcUsdc), 0, block.timestamp - 1);
    }

    function test_revert_routeLength() public {
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        vm.startPrank(owner);
        vm.expectRevert(GreekFlashExerciser.BadRoute.selector);
        ex.flashExercise(address(opt), 0.1e8, new address[](0), 0, block.timestamp);
        vm.expectRevert(GreekFlashExerciser.BadRoute.selector);
        ex.flashExercise(address(opt), 0.1e8, new address[](3), 0, block.timestamp);
        vm.stopPrank();
    }

    function test_revert_routeNotReachingUsdc() public {
        // One LST/WETH pool for an LST call: the exercise wants USDC the route never produced.
        MockOption opt = _option(lst, usdc, 2000e18, false, 1e18);
        _approve(opt, 1e18);
        vm.prank(owner);
        vm.expectRevert();
        ex.flashExercise(address(opt), 1e18, _one(lstWeth), 0, block.timestamp);
    }

    function test_revert_untrustedFactory() public {
        MockGreekFactory other = new MockGreekFactory();
        MockOption opt = other.create(wbtc, usdc, 50_000e18, false, EXPIRY, WINDOW);
        vm.prank(owner);
        vm.expectRevert(GreekFlashExerciser.UntrustedOption.selector);
        ex.flashExercise(address(opt), 1, _one(btcUsdc), 0, block.timestamp);
    }

    function test_revert_receiptNotFromFactory() public {
        // An option that names our factory but whose receipt the factory never deployed.
        MockReceipt r = new MockReceipt(address(factory), wbtc, usdc, 50_000e18);
        MockOption opt = new MockOption(address(factory), r, false, EXPIRY, EXPIRY + WINDOW);
        r.setOption(address(opt));
        vm.prank(owner);
        vm.expectRevert(GreekFlashExerciser.UntrustedOption.selector);
        ex.flashExercise(address(opt), 1, _one(btcUsdc), 0, block.timestamp);
    }

    function test_revert_beforeExpiry() public {
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        vm.warp(EXPIRY - 1);
        _approve(opt, 0.1e8);
        vm.prank(owner);
        vm.expectRevert(MockOption.InvalidExercise.selector);
        ex.flashExercise(address(opt), 0.1e8, _one(btcUsdc), 0, block.timestamp);
    }

    // ---------------------------------------------------------------- helpers

    function _pool(MockERC20 t0, MockERC20 t1, uint256 n, uint256 d, uint256 fee) internal returns (MockV3Pool p) {
        p = new MockV3Pool(address(t0), address(t1), n, d, fee);
        t0.mint(address(p), 1e30);
        t1.mint(address(p), 1e30);
    }

    function _option(MockERC20 coll, MockERC20 cons, uint256 strike, bool isPut, uint256 amount)
        internal
        returns (MockOption opt)
    {
        vm.warp(EXPIRY - 1 days);
        opt = factory.create(coll, cons, strike, isPut, EXPIRY, WINDOW);
        coll.mint(writer, amount);
        vm.startPrank(writer);
        coll.approve(address(opt), amount);
        opt.write(owner, amount);
        vm.stopPrank();
        vm.warp(EXPIRY + 300);
    }

    function _one(MockV3Pool p) internal pure returns (address[] memory r) {
        r = new address[](1);
        r[0] = address(p);
    }

    function _two(MockV3Pool a, MockV3Pool b) internal pure returns (address[] memory r) {
        r = new address[](2);
        (r[0], r[1]) = (address(a), address(b));
    }

    function _approve(MockOption opt, uint256 amount) internal {
        vm.prank(owner);
        opt.approve(address(ex), amount);
    }

    function _run(MockOption opt, uint256 amount, address[] memory route, uint256 minProfit)
        internal
        returns (uint256 profit)
    {
        _approve(opt, amount);
        address stable = opt.isPut() ? opt.collateral() : opt.consideration();
        uint256 before = MockERC20(stable).balanceOf(owner);
        vm.prank(owner);
        profit = ex.flashExercise(address(opt), amount, route, minProfit, block.timestamp);
        assertEq(MockERC20(stable).balanceOf(owner) - before, profit, "owner got the profit");
        assertGe(profit, minProfit);
    }

    function _assertClean(MockOption opt) internal view {
        address e = address(ex);
        assertEq(usdc.balanceOf(e), 0, "usdc left");
        assertEq(weth.balanceOf(e), 0, "weth left");
        assertEq(wbtc.balanceOf(e), 0, "wbtc left");
        assertEq(lst.balanceOf(e), 0, "lst left");
        assertEq(opt.balanceOf(e), 0, "options left");
        assertEq(opt.allowance(owner, e), 0, "option allowance left");
        assertEq(MockERC20(opt.consideration()).allowance(e, address(factory)), 0, "factory allowance left");
    }

    function _inv(uint256 k) internal pure returns (uint256) {
        return uint256(1e36) / k;
    }
}

/// During its swap, has another contract call the exerciser's callback.
contract StrayCallerPool {
    address public immutable token0;
    address public immutable token1;
    Stray immutable stray = new Stray();

    constructor(address t0, address t1) {
        (token0, token1) = (t0, t1);
    }

    function swap(address to, bool, int256, uint160, bytes calldata data) external returns (int256, int256) {
        stray.poke(to, data);
        return (0, 0);
    }
}

contract Stray {
    function poke(address ex, bytes calldata data) external {
        GreekFlashExerciser(ex).uniswapV3SwapCallback(1, -1, data);
    }
}
