// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {GreekFlashExerciseV3} from "../src/GreekFlashExerciseV3.sol";
import {V3Quoter} from "../src/V3Quoter.sol";
import {MockERC20, MockGreekFactory, MockOption, MockReceipt, MockV3Pool} from "./mocks/Mocks.sol";

/// Unit tests against fixed-price v3-style mock pools, with mock Greek options.
contract GreekFlashExerciseV3Test is Test {
    MockERC20 usdc;
    MockERC20 weth;
    MockERC20 wbtc; // 8 decimals
    MockERC20 lst; // 18 decimals, priced in WETH (cbETH-like)
    MockGreekFactory factory;
    GreekFlashExerciseV3 ex;
    V3Quoter q;

    address holder = makeAddr("holder");
    address holder2 = makeAddr("holder2");
    address writer = makeAddr("writer");
    address attacker = makeAddr("attacker");

    uint256 constant PERM_EXERCISE = 1 << 4;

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
        ex = new GreekFlashExerciseV3(address(factory));
        q = new V3Quoter();
        _grant(holder);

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

    function test_partialAmount_leavesRestWithHolder() public {
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.3e8);
        _run(opt, 0.1e8, _one(btcUsdc), 0);
        assertEq(opt.balanceOf(holder), 0.2e8);
        _assertClean(opt);
    }

    function test_secondHolder_sameDeployment() public {
        // Two holders use one deployment; each exercises their own options and gets their own profit.
        MockOption a = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        MockOption b = _optionFor(holder2, wbtc, usdc, 50_000e18, false, 0.2e8);
        _grant(holder2);
        assertEq(_runAs(holder2, b, 0.2e8, _one(btcUsdc), 0), 1994e6);
        assertEq(a.balanceOf(holder), 0.1e8, "the first holder's options are untouched");
        assertEq(_run(a, 0.1e8, _one(btcUsdc), 0), 997e6);
        _assertClean(a);
        _assertClean(b);
    }

    function testFuzz_call_profitMatchesHolderDelta(uint256 amount, uint256 strike, bool twoPools) public {
        amount = bound(amount, 1e12, 10e18);
        strike = bound(strike, 100e18, 2100e18);
        MockOption opt = _option(lst, usdc, strike, false, amount);
        _run(opt, amount, twoPools ? _two(lstWeth, wethUsdc) : _two(wethLst, usdcWeth), 0);
        _assertClean(opt);
    }

    function testFuzz_put_profitMatchesHolderDelta(uint256 amount, uint256 k) public {
        amount = bound(amount, 1e6, 1_000_000e6);
        k = bound(k, 2300e18, 10_000e18);
        MockOption opt = _option(usdc, lst, _inv(k), true, amount);
        _run(opt, amount, _two(lstWeth, wethUsdc), 0);
        _assertClean(opt);
    }

    // ---------------------------------------------------------------- quotes

    function testFuzz_quoteExact_callPartialFill(bool flipped) public {
        MockV3Pool pool = flipped ? usdcBtc : btcUsdc;
        pool.setMaxOut(5500e6);
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        (uint256 paid, uint256 owed) = q.quote(address(pool), address(wbtc), int256(0.1e8));
        uint256 profit = paid - opt.receiptC().toConsideration(0.1e8, true);
        assertEq(profit, 500e6, "raw quote appears profitable");

        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseV3.PartialFill.selector);
        ex.flashExercise(address(opt), 0.1e8, _one(pool), profit, block.timestamp);
        assertEq(opt.balanceOf(holder), 0.1e8);
        assertEq(owed, 9_171_252, "raw quote preserves the partial fill");
        vm.expectRevert(V3Quoter.PartialFill.selector);
        q.quoteExact(address(pool), address(wbtc), int256(0.1e8));
        _assertClean(opt);
    }

    function testFuzz_quoteExact_putPartialFill(bool flipped) public {
        MockV3Pool pool = flipped ? usdcBtc : btcUsdc;
        pool.setMaxOut(0.09e8);
        MockOption opt = _option(usdc, wbtc, _inv(70_000e18), true, 7000e6);
        uint256 need = opt.receiptC().toConsideration(7000e6, true);
        (uint256 paid, uint256 owed) = q.quote(address(pool), address(usdc), -int256(need));
        assertLt(owed, 7000e6, "raw quote appears profitable");

        vm.prank(holder);
        vm.expectRevert(); // The partial buy cannot supply the consideration needed to exercise.
        ex.flashExercise(address(opt), 7000e6, _one(pool), 7000e6 - owed, block.timestamp);
        assertEq(opt.balanceOf(holder), 7000e6);
        assertEq(paid, 0.09e8, "raw quote preserves the partial fill");
        vm.expectRevert(V3Quoter.PartialFill.selector);
        q.quoteExact(address(pool), address(usdc), -int256(need));
        _assertClean(opt);
    }

    function testFuzz_quoteExact_callPartialSecondHop(bool flipped) public {
        MockV3Pool first = flipped ? wethLst : lstWeth;
        MockV3Pool second = flipped ? usdcWeth : wethUsdc;
        second.setMaxOut(2100e6);
        MockOption opt = _option(lst, usdc, 2000e18, false, 1e18);
        (uint256 wethOut,) = q.quoteExact(address(first), address(lst), int256(1e18));
        (uint256 paid, uint256 owed) = q.quote(address(second), address(weth), int256(wethOut));
        assertLt(owed, wethOut, "second hop is partial");
        uint256 profit = paid - opt.receiptC().toConsideration(1e18, true);
        assertEq(profit, 100e6, "raw quote appears profitable");

        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseV3.PartialFill.selector);
        ex.flashExercise(address(opt), 1e18, _two(first, second), profit, block.timestamp);
        assertEq(opt.balanceOf(holder), 1e18);
        vm.expectRevert(V3Quoter.PartialFill.selector);
        q.quoteExact(address(second), address(weth), int256(wethOut));
        _assertClean(opt);
    }

    function testFuzz_quoteExact_putPartialSecondHop(bool flipped) public {
        MockV3Pool first = flipped ? wethLst : lstWeth;
        MockV3Pool second = flipped ? usdcWeth : wethUsdc;
        second.setMaxOut(1e18);
        MockOption opt = _option(usdc, lst, _inv(2400e18), true, 2400e6);
        uint256 need = opt.receiptC().toConsideration(2400e6, true);
        (, uint256 wethOwed) = q.quoteExact(address(first), address(weth), -int256(need));
        (uint256 paid, uint256 owed) = q.quote(address(second), address(usdc), -int256(wethOwed));
        assertLt(paid, wethOwed, "second hop is partial");
        assertLt(owed, 2400e6, "raw quote appears profitable");

        vm.prank(holder);
        vm.expectRevert(); // The second pool cannot supply the WETH owed to the first pool.
        ex.flashExercise(address(opt), 2400e6, _two(first, second), 2400e6 - owed, block.timestamp);
        assertEq(opt.balanceOf(holder), 2400e6);
        vm.expectRevert(V3Quoter.PartialFill.selector);
        q.quoteExact(address(second), address(usdc), -int256(wethOwed));
        _assertClean(opt);
    }

    function testFuzz_quoteExact_callFullFill(bool flipped) public {
        MockV3Pool pool = flipped ? usdcBtc : btcUsdc;
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        (uint256 paid, uint256 owed) = q.quoteExact(address(pool), address(wbtc), int256(0.1e8));
        (uint256 rawPaid, uint256 rawOwed) = q.quote(address(pool), address(wbtc), int256(0.1e8));
        assertEq(paid, rawPaid);
        assertEq(owed, rawOwed);
        assertEq(owed, 0.1e8);
        uint256 profit = paid - opt.receiptC().toConsideration(0.1e8, true);
        assertEq(_run(opt, 0.1e8, _one(pool), profit), profit);
        _assertClean(opt);
    }

    function testFuzz_quoteExact_putFullFill(bool flipped) public {
        MockV3Pool pool = flipped ? usdcBtc : btcUsdc;
        MockOption opt = _option(usdc, wbtc, _inv(70_000e18), true, 7000e6);
        uint256 need = opt.receiptC().toConsideration(7000e6, true);
        (uint256 paid, uint256 owed) = q.quoteExact(address(pool), address(usdc), -int256(need));
        (uint256 rawPaid, uint256 rawOwed) = q.quote(address(pool), address(usdc), -int256(need));
        assertEq(paid, rawPaid);
        assertEq(owed, rawOwed);
        assertEq(paid, need);
        uint256 profit = 7000e6 - owed;
        assertEq(_run(opt, 7000e6, _one(pool), profit), profit);
        _assertClean(opt);
    }

    function testFuzz_quoteExact_callFullFillTwoPools(bool flipped) public {
        MockV3Pool first = flipped ? wethLst : lstWeth;
        MockV3Pool second = flipped ? usdcWeth : wethUsdc;
        MockOption opt = _option(lst, usdc, 2000e18, false, 1e18);
        (uint256 wethOut, uint256 underlyingOwed) = q.quoteExact(address(first), address(lst), int256(1e18));
        (uint256 usdcOut, uint256 wethOwed) = q.quoteExact(address(second), address(weth), int256(wethOut));
        assertEq(underlyingOwed, 1e18);
        assertEq(wethOwed, wethOut);
        uint256 profit = usdcOut - opt.receiptC().toConsideration(1e18, true);
        assertEq(_run(opt, 1e18, _two(first, second), profit), profit);
        _assertClean(opt);
    }

    function testFuzz_quoteExact_putFullFillTwoPools(bool flipped) public {
        MockV3Pool first = flipped ? wethLst : lstWeth;
        MockV3Pool second = flipped ? usdcWeth : wethUsdc;
        MockOption opt = _option(usdc, lst, _inv(2400e18), true, 2400e6);
        uint256 need = opt.receiptC().toConsideration(2400e6, true);
        (uint256 underlyingOut, uint256 wethOwed) = q.quoteExact(address(first), address(weth), -int256(need));
        (uint256 wethOut, uint256 usdcOwed) = q.quoteExact(address(second), address(usdc), -int256(wethOwed));
        assertEq(underlyingOut, need);
        assertEq(wethOut, wethOwed);
        uint256 profit = 2400e6 - usdcOwed;
        assertEq(_run(opt, 2400e6, _two(first, second), profit), profit);
        _assertClean(opt);
    }

    // ---------------------------------------------------------------- reverts

    function test_revert_minProfit() public {
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(GreekFlashExerciseV3.ProfitBelowMin.selector, 997e6, 997e6 + 1));
        ex.flashExercise(address(opt), 0.1e8, _one(btcUsdc), 997e6 + 1, block.timestamp);
    }

    function test_revert_callOutOfTheMoney() public {
        // K=61,000 > 60,000 * 0.9995: the sale doesn't cover the strike, so the exercise can't pay it
        MockOption opt = _option(wbtc, usdc, 61_000e18, false, 0.1e8);
        vm.prank(holder);
        vm.expectRevert();
        ex.flashExercise(address(opt), 0.1e8, _one(btcUsdc), 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 0.1e8);
    }

    function test_revert_putOutOfTheMoney() public {
        // K=59,000: the BTC costs more than the put pays, so the pool can't be paid
        MockOption opt = _option(usdc, wbtc, _inv(59_000e18), true, 5900e6);
        vm.prank(holder);
        vm.expectRevert();
        ex.flashExercise(address(opt), 5900e6, _one(btcUsdc), 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 5900e6);
    }

    function test_revert_partialFill() public {
        // The pool can pay out only 5,500 USDC, so it takes less WBTC than asked. The strike is covered,
        // but the exercise is refused instead of handing back unsold WBTC.
        btcUsdc.setMaxOut(5500e6);
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseV3.PartialFill.selector);
        ex.flashExercise(address(opt), 0.1e8, _one(btcUsdc), 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 0.1e8);
    }

    function test_revert_partialFill_secondPool() public {
        wethUsdc.setMaxOut(2100e6);
        MockOption opt = _option(lst, usdc, 2000e18, false, 1e18);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseV3.PartialFill.selector);
        ex.flashExercise(address(opt), 1e18, _two(lstWeth, wethUsdc), 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 1e18);
    }

    function test_revert_noGrant() public {
        // A holder who never granted Perm.EXERCISE: the option refuses the exerciser.
        MockOption opt = _optionFor(holder2, wbtc, usdc, 50_000e18, false, 0.1e8);
        vm.prank(holder2);
        vm.expectRevert(MockOption.Unauthorized.selector);
        ex.flashExercise(address(opt), 0.1e8, _one(btcUsdc), 0, block.timestamp);
    }

    function test_revert_cannotExerciseAnotherHoldersOptions() public {
        // The attacker has a grant of their own and names the holder's option: only the caller's own
        // balance can be burned, and the attacker has none.
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        _grant(attacker);
        vm.prank(attacker);
        vm.expectRevert();
        ex.flashExercise(address(opt), 0.1e8, _one(btcUsdc), 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 0.1e8);
    }

    function test_revert_rewrittenContext_cannotExerciseAnotherHolder() public {
        // The attacker routes through their own pool, which pays the strike and calls back with the
        // context renamed to the holder. If that were accepted the pool would take the holder's
        // collateral for the strike. The context must be the one committed in flashExercise.
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        RewritingPool evil = new RewritingPool(address(wbtc), address(usdc), holder);
        usdc.mint(address(evil), 5000e6);
        vm.prank(attacker);
        vm.expectRevert(GreekFlashExerciseV3.Unauthorized.selector);
        ex.flashExercise(address(opt), 0.1e8, _one(MockV3Pool(address(evil))), 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 0.1e8);
    }

    function test_revert_reentered() public {
        // A pool calls flashExercise again while the first call is open.
        ReenteringPool bad = new ReenteringPool(address(wbtc), address(usdc));
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseV3.Reentered.selector);
        ex.flashExercise(address(opt), 0.1e8, _one(MockV3Pool(address(bad))), 0, block.timestamp);
    }

    function test_reenteringCollateral_refusedAtBothEntryPoints() public {
        // The option's collateral is a token that, on every transfer, tries flashExercise and the callback
        // (with the committed context). Both are refused each time and the exercise still completes.
        ReenteringToken hook = new ReenteringToken("Hook", "HOOK", 8);
        MockV3Pool pool = _pool(hook, usdc, 600, 1, 500);
        MockOption opt = _option(hook, usdc, 50_000e18, false, 0.1e8);
        address[] memory route = _one(pool);
        hook.arm(ex, address(opt), 0.1e8, route, _ctx(opt, 0.1e8, 5000e6, route, address(usdc), address(hook)));

        assertEq(_run(opt, 0.1e8, route, 0), 997e6);
        assertEq(hook.attempts(), 2, "collateral to the exerciser, then to the pool");
        assertEq(hook.refused(), hook.attempts());
    }

    function test_reenteringStable_refusedAtBothEntryPoints() public {
        // The same token as the consideration: it also runs while the pool's swap is open (a refused
        // spoof must not consume the pool's own callback) and inside the profit transfer.
        ReenteringToken hook = new ReenteringToken("Hook", "HOOK", 6);
        MockV3Pool pool = _pool(wbtc, hook, 600, 1, 500);
        MockOption opt = _option(wbtc, hook, 50_000e18, false, 0.1e8);
        address[] memory route = _one(pool);
        hook.arm(ex, address(opt), 0.1e8, route, _ctx(opt, 0.1e8, 5000e6, route, address(hook), address(wbtc)));

        assertEq(_run(opt, 0.1e8, route, 0), 997e6);
        assertEq(hook.attempts(), 3, "pool payout, strike pull, profit transfer");
        assertEq(hook.refused(), hook.attempts());
    }

    function test_revert_bothDeltasOwed() public {
        // A pool that claims it is owed both tokens is not a v3 pool.
        BothOwedPool bad = new BothOwedPool(address(wbtc), address(usdc));
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseV3.BadRoute.selector);
        ex.flashExercise(address(opt), 0.1e8, _one(MockV3Pool(address(bad))), 0, block.timestamp);
    }

    function test_silentPool_exercisesNothing_lateCallbackRefused() public {
        // A pool that returns without calling back: nothing is exercised and the holder keeps the
        // options. It can't call back afterwards either.
        SilentPool silent = new SilentPool(address(wbtc), address(usdc));
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        address[] memory route = _one(MockV3Pool(address(silent)));
        vm.prank(holder);
        assertEq(ex.flashExercise(address(opt), 0.1e8, route, 0, block.timestamp), 0);
        assertEq(opt.balanceOf(holder), 0.1e8);

        bytes memory data = _ctx(opt, 0.1e8, 5000e6, route, address(usdc), address(wbtc));
        vm.expectRevert(GreekFlashExerciseV3.Unauthorized.selector);
        silent.late(address(ex), data);
    }

    function test_revert_callbackSpoof_directCall() public {
        vm.prank(attacker);
        vm.expectRevert(GreekFlashExerciseV3.Unauthorized.selector);
        ex.uniswapV3SwapCallback(1, -1, "");
    }

    function test_revert_callbackSpoof_fromRealPoolOutsideOurCall() public {
        vm.prank(address(btcUsdc));
        vm.expectRevert(GreekFlashExerciseV3.Unauthorized.selector);
        ex.uniswapV3SwapCallback(1, -1, "");
    }

    function test_revert_callbackSpoof_strayCallerDuringOurCall() public {
        // While our swap is open, a contract other than the pool calls back: refused.
        StrayCallerPool bad = new StrayCallerPool(address(wbtc), address(usdc));
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseV3.Unauthorized.selector);
        ex.flashExercise(address(opt), 0.1e8, _one(MockV3Pool(address(bad))), 0, block.timestamp);
    }

    function test_revert_callbackReplay_samePoolTwice() public {
        // The right pool calls back a second time after a good swap: the slot was cleared on first use.
        btcUsdc.setReplay(true);
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseV3.Unauthorized.selector);
        ex.flashExercise(address(opt), 0.1e8, _one(btcUsdc), 0, block.timestamp);
    }

    function test_revert_deadline() public {
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseV3.DeadlinePassed.selector);
        ex.flashExercise(address(opt), 0.1e8, _one(btcUsdc), 0, block.timestamp - 1);
    }

    function test_revert_routeLength() public {
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        vm.startPrank(holder);
        vm.expectRevert(GreekFlashExerciseV3.BadRoute.selector);
        ex.flashExercise(address(opt), 0.1e8, new address[](0), 0, block.timestamp);
        vm.expectRevert(GreekFlashExerciseV3.BadRoute.selector);
        ex.flashExercise(address(opt), 0.1e8, new address[](3), 0, block.timestamp);
        // the same pool twice
        vm.expectRevert(GreekFlashExerciseV3.BadRoute.selector);
        ex.flashExercise(address(opt), 0.1e8, _two(btcUsdc, btcUsdc), 0, block.timestamp);
        vm.stopPrank();
    }

    function test_revert_routeNotReachingUsdc() public {
        // One LST/WETH pool for an LST call: the exercise wants USDC the route never produced.
        MockOption opt = _option(lst, usdc, 2000e18, false, 1e18);
        vm.prank(holder);
        vm.expectRevert();
        ex.flashExercise(address(opt), 1e18, _one(lstWeth), 0, block.timestamp);
    }

    function test_revert_untrustedFactory() public {
        MockGreekFactory other = new MockGreekFactory();
        MockOption opt = other.create(wbtc, usdc, 50_000e18, false, EXPIRY, WINDOW);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseV3.UntrustedOption.selector);
        ex.flashExercise(address(opt), 1, _one(btcUsdc), 0, block.timestamp);
    }

    function test_revert_receiptNotFromFactory() public {
        // An option that names our factory but whose receipt the factory never deployed.
        MockReceipt r = new MockReceipt(address(factory), wbtc, usdc, 50_000e18);
        MockOption opt = new MockOption(address(factory), r, false, EXPIRY, EXPIRY + WINDOW);
        r.setOption(address(opt));
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseV3.UntrustedOption.selector);
        ex.flashExercise(address(opt), 1, _one(btcUsdc), 0, block.timestamp);
    }

    function test_revert_beforeExpiry() public {
        MockOption opt = _option(wbtc, usdc, 50_000e18, false, 0.1e8);
        vm.warp(EXPIRY - 1);
        vm.prank(holder);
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
        returns (MockOption)
    {
        return _optionFor(holder, coll, cons, strike, isPut, amount);
    }

    function _optionFor(address to, MockERC20 coll, MockERC20 cons, uint256 strike, bool isPut, uint256 amount)
        internal
        returns (MockOption opt)
    {
        vm.warp(EXPIRY - 1 days);
        opt = factory.create(coll, cons, strike, isPut, EXPIRY, WINDOW);
        coll.mint(writer, amount);
        vm.startPrank(writer);
        coll.approve(address(opt), amount);
        opt.write(to, amount);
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

    /// The one-time setup a holder does: let the exerciser exercise their options.
    function _grant(address who) internal {
        vm.prank(who);
        factory.addPermissions(address(ex), PERM_EXERCISE);
    }

    function _run(MockOption opt, uint256 amount, address[] memory route, uint256 minProfit)
        internal
        returns (uint256)
    {
        return _runAs(holder, opt, amount, route, minProfit);
    }

    function _runAs(address who, MockOption opt, uint256 amount, address[] memory route, uint256 minProfit)
        internal
        returns (uint256 profit)
    {
        address stable = opt.isPut() ? opt.collateral() : opt.consideration();
        uint256 before = MockERC20(stable).balanceOf(who);
        vm.prank(who);
        profit = ex.flashExercise(address(opt), amount, route, minProfit, block.timestamp);
        assertEq(MockERC20(stable).balanceOf(who) - before, profit, "the caller got the profit");
        assertGe(profit, minProfit);
    }

    function _assertClean(MockOption opt) internal view {
        address e = address(ex);
        assertEq(usdc.balanceOf(e), 0, "usdc left");
        assertEq(weth.balanceOf(e), 0, "weth left");
        assertEq(wbtc.balanceOf(e), 0, "wbtc left");
        assertEq(lst.balanceOf(e), 0, "lst left");
        assertEq(opt.balanceOf(e), 0, "options left");
        assertEq(MockERC20(opt.consideration()).allowance(e, address(factory)), 0, "factory allowance left");
    }

    /// The context flashExercise commits to for the holder's call on `opt`.
    function _ctx(
        MockOption opt,
        uint256 amount,
        uint256 strike,
        address[] memory route,
        address stable,
        address underlying
    ) internal view returns (bytes memory) {
        return abi.encode(
            GreekFlashExerciseV3.Ctx(holder, address(opt), amount, strike, route, false, stable, underlying)
        );
    }

    function _inv(uint256 k) internal pure returns (uint256) {
        return uint256(1e36) / k;
    }
}

contract PoolStub {
    address public immutable token0;
    address public immutable token1;

    constructor(address t0, address t1) {
        (token0, token1) = (t0, t1);
    }
}

/// During its swap, has another contract call the exerciser's callback.
contract StrayCallerPool is PoolStub {
    Stray immutable stray = new Stray();

    constructor(address t0, address t1) PoolStub(t0, t1) {}

    function swap(address to, bool, int256, uint160, bytes calldata data) external returns (int256, int256) {
        stray.poke(to, data);
        return (0, 0);
    }
}

contract Stray {
    function poke(address ex, bytes calldata data) external {
        GreekFlashExerciseV3(ex).uniswapV3SwapCallback(1, -1, data);
    }
}

/// Pays the strike itself and calls back with the context renamed to `victim`, asking for the collateral.
contract RewritingPool is PoolStub {
    address immutable victim;

    constructor(address t0, address t1, address v) PoolStub(t0, t1) {
        victim = v;
    }

    function swap(address to, bool, int256, uint160, bytes calldata data) external returns (int256, int256) {
        GreekFlashExerciseV3.Ctx memory c = abi.decode(data, (GreekFlashExerciseV3.Ctx));
        c.holder = victim;
        require(MockERC20(token1).transfer(to, c.strike));
        (int256 a0, int256 a1) = (int256(c.amount), -int256(c.strike));
        GreekFlashExerciseV3(to).uniswapV3SwapCallback(a0, a1, abi.encode(c));
        return (a0, a1);
    }
}

/// Calls flashExercise again from inside its swap.
contract ReenteringPool is PoolStub {
    constructor(address t0, address t1) PoolStub(t0, t1) {}

    function swap(address to, bool, int256, uint160, bytes calldata data) external returns (int256, int256) {
        GreekFlashExerciseV3.Ctx memory c = abi.decode(data, (GreekFlashExerciseV3.Ctx));
        GreekFlashExerciseV3(to).flashExercise(c.option, c.amount, c.pools, 0, block.timestamp);
        return (0, 0);
    }
}

/// Calls back claiming it is owed both tokens.
contract BothOwedPool is PoolStub {
    constructor(address t0, address t1) PoolStub(t0, t1) {}

    function swap(address to, bool, int256, uint160, bytes calldata data) external returns (int256, int256) {
        GreekFlashExerciseV3(to).uniswapV3SwapCallback(1, 1, data);
        return (0, 0);
    }
}

/// Reports a full fill of token0 without paying out or calling back; can call back later.
contract SilentPool is PoolStub {
    constructor(address t0, address t1) PoolStub(t0, t1) {}

    function swap(address, bool, int256 amountSpecified, uint160, bytes calldata)
        external
        pure
        returns (int256, int256)
    {
        return (amountSpecified, 0);
    }

    function late(address ex, bytes calldata data) external {
        GreekFlashExerciseV3(ex).uniswapV3SwapCallback(1, -1, data);
    }
}

/// A token that, once armed, tries both of the exerciser's entry points on every transfer and counts the
/// attempts that were refused with the expected error.
contract ReenteringToken is MockERC20 {
    GreekFlashExerciseV3 ex;
    address option;
    uint256 amount;
    address[] pools;
    bytes data;
    uint256 public attempts;
    uint256 public refused;

    constructor(string memory n, string memory s, uint8 d) MockERC20(n, s, d) {}

    function arm(
        GreekFlashExerciseV3 ex_,
        address option_,
        uint256 amount_,
        address[] memory pools_,
        bytes memory data_
    ) external {
        (ex, option, amount, pools, data) = (ex_, option_, amount_, pools_, data_);
    }

    function _move(address from, address to, uint256 value) internal override {
        if (address(ex) != address(0)) {
            ++attempts;
            bool lockHeld;
            bool callbackClosed;
            try ex.flashExercise(option, amount, pools, 0, block.timestamp) {}
            catch (bytes memory err) {
                lockHeld = bytes4(err) == GreekFlashExerciseV3.Reentered.selector;
            }
            try ex.uniswapV3SwapCallback(1, -1, data) {}
            catch (bytes memory err) {
                callbackClosed = bytes4(err) == GreekFlashExerciseV3.Unauthorized.selector;
            }
            if (lockHeld && callbackClosed) ++refused;
        }
        super._move(from, to, value);
    }
}
