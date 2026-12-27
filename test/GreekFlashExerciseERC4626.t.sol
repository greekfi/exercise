// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {GreekFlashExerciseERC4626} from "../src/GreekFlashExerciseERC4626.sol";
import {MockERC20, MockGreekFactory, MockOption, MockReceipt, MockV3Pool} from "./mocks/Mocks.sol";

/// @dev Minimal ERC-4626 vault over a MockERC20 with configurable decimals (e.g. 18 over 6-dec USDC).
///      Uses standard ERC-4626 rounding: previewRedeem rounds down, previewWithdraw rounds up.
contract MockERC4626 is MockERC20 {
    MockERC20 public immutable underlying;
    uint256 private immutable unitOffset; // 10 ** (vaultDecimals - assetDecimals) for initial 1:1 rate

    constructor(MockERC20 asset_, string memory n, string memory s, uint8 d) MockERC20(n, s, d) {
        underlying = asset_;
        uint8 ad = asset_.decimals();
        require(d >= ad, "vault decimals < asset decimals");
        unitOffset = 10 ** (d - ad);
    }

    function asset() public view virtual returns (address) {
        return address(underlying);
    }

    function totalAssets() public view returns (uint256) {
        return underlying.balanceOf(address(this));
    }

    function previewDeposit(uint256 assets) public view returns (uint256) {
        uint256 s = totalSupply;
        uint256 a = totalAssets();
        return s == 0 ? assets * unitOffset : (assets * s) / a;
    }

    function previewRedeem(uint256 shares) public view returns (uint256) {
        uint256 s = totalSupply;
        uint256 a = totalAssets();
        return s == 0 ? shares / unitOffset : (shares * a) / s;
    }

    function previewWithdraw(uint256 assets) public view returns (uint256) {
        uint256 s = totalSupply;
        uint256 a = totalAssets();
        return s == 0 ? assets * unitOffset : (assets * s + a - 1) / a;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        shares = previewDeposit(assets);
        require(underlying.transferFrom(msg.sender, address(this), assets));
        mint(receiver, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner) public virtual returns (uint256 shares) {
        shares = previewWithdraw(assets);
        if (msg.sender != owner) {
            uint256 a = allowance[owner][msg.sender];
            if (a != type(uint256).max) allowance[owner][msg.sender] = a - shares;
        }
        burn(owner, shares);
        require(underlying.transfer(receiver, assets));
    }

    function redeem(uint256 shares, address receiver, address owner) public virtual returns (uint256 assets) {
        if (msg.sender != owner) {
            uint256 a = allowance[owner][msg.sender];
            if (a != type(uint256).max) allowance[owner][msg.sender] = a - shares;
        }
        assets = previewRedeem(shares);
        burn(owner, shares);
        require(underlying.transfer(receiver, assets));
    }
}

/// Unit tests for GreekFlashExerciseERC4626 against fixed-price mock pools, mock Greek options, and a
/// realistic 18-decimal ERC-4626 vault over 6-decimal USDC.
contract GreekFlashExerciseERC4626Test is Test {
    MockERC20 usdc;
    MockERC20 weth;
    MockERC20 wbtc; // 8 decimals
    MockERC20 lst; // 18 decimals, priced in WETH (cbETH-like)
    MockERC4626 vault; // 18-decimal ERC-4626 vault over 6-decimal USDC (sirloinUSDC-like)
    MockGreekFactory factory;
    GreekFlashExerciseERC4626 ex;

    address holder = makeAddr("holder");
    address holder2 = makeAddr("holder2");
    address writer = makeAddr("writer");
    address attacker = makeAddr("attacker");

    uint256 constant PERM_EXERCISE = 1 << 4;
    uint256 constant EXPIRY = 1_800_000_000;
    uint256 constant WINDOW = 3600;

    // Every pair in both token orders so both swap directions are covered.
    MockV3Pool wethUsdc; // token0 WETH, 2,000 USDC, 0.05%
    MockV3Pool usdcWeth; // token0 USDC, same price
    MockV3Pool btcUsdc; // token0 WBTC, 60,000 USDC, 0.05%
    MockV3Pool usdcBtc; // token0 USDC, same price
    MockV3Pool lstWeth; // token0 LST, 1.1 WETH, 0.01%
    MockV3Pool wethLst; // token0 WETH, same price

    function setUp() public {
        vm.warp(EXPIRY - 1 days);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        wbtc = new MockERC20("Wrapped BTC", "WBTC", 8);
        lst = new MockERC20("Liquid staked ETH", "LST", 18);
        vault = new MockERC4626(usdc, "Sirloin USDC", "sirloinUSDC", 18);
        factory = new MockGreekFactory();
        ex = new GreekFlashExerciseERC4626(address(factory));
        _grant(holder);

        // Seed vault with initial liquidity + 2% accrued yield (1 share ~= 1.02 USDC, like sirloinUSDC).
        usdc.mint(address(this), 1_000_000e6);
        usdc.approve(address(vault), 1_000_000e6);
        vault.deposit(1_000_000e6, address(this));
        usdc.mint(address(vault), 20_000e6); // +2% yield -> non-1:1 share price

        wethUsdc = _pool(weth, usdc, 2, 1e9, 500); // 1e18 raw WETH -> 2,000e6 raw USDC
        usdcWeth = _pool(usdc, weth, 1e9, 2, 500);
        btcUsdc = _pool(wbtc, usdc, 600, 1, 500); // 1e8 raw WBTC -> 60,000e6 raw USDC
        usdcBtc = _pool(usdc, wbtc, 1, 600, 500);
        lstWeth = _pool(lst, weth, 11, 10, 100);
        wethLst = _pool(weth, lst, 10, 11, 100);
    }

    // ---------------------------------------------------------------- happy paths: keepAsset (keepShares = false)

    function test_put_onePool_keepAsset() public {
        // WETH put backed by 5,000 shares (~5,100 USDC); strike delivers 2 WETH (~4,002 USDC cost).
        uint256 shares = 5000e18;
        uint256 strike = _inv(2500e18); // 0.0004 WETH per share -> 2 WETH for 5,000 shares
        MockOption opt = _putOption(weth, strike, shares);

        uint256 need = MockReceipt(opt.receipt()).toConsideration(shares, true);
        uint256 usdcCost = _costOf(need, 1e9, 2, 500);
        uint256 expectedProfit = vault.previewRedeem(shares) - usdcCost;

        uint256 profit = _exercise(holder, opt, shares, _one(wethUsdc), false, expectedProfit);
        assertEq(profit, expectedProfit);
        _assertClean(opt);
    }

    function test_put_onePool_keepAsset_flippedOrder() public {
        uint256 shares = 5000e18;
        MockOption opt = _putOption(weth, _inv(2500e18), shares);
        uint256 need = MockReceipt(opt.receipt()).toConsideration(shares, true);
        uint256 expectedProfit = vault.previewRedeem(shares) - _costOf(need, 1e9, 2, 500);

        assertEq(_exercise(holder, opt, shares, _one(usdcWeth), false, expectedProfit), expectedProfit);
        _assertClean(opt);
    }

    function test_put_onePool_cbBtc_8decimals_keepAsset_and_keepShares() public {
        // 7,000 shares (~7,140 USDC), strike delivers 0.1 WBTC (~6,003 USDC cost).
        uint256 shares = 7000e18;
        uint256 strike = _inv(70_000e18);

        MockOption optA = _putOption(wbtc, strike, shares);
        uint256 need = MockReceipt(optA.receipt()).toConsideration(shares, true);
        uint256 cost = _costOf(need, 1, 600, 500);
        assertEq(_exercise(holder, optA, shares, _one(btcUsdc), false, 0), vault.previewRedeem(shares) - cost);
        _assertClean(optA);

        MockOption optB = _putOption(wbtc, strike, shares);
        uint256 expectedShares = shares - vault.previewWithdraw(cost);
        assertEq(_exercise(holder, optB, shares, _one(usdcBtc), true, 0), expectedShares);
        _assertClean(optB);
    }

    function test_put_twoPools_lstThroughWeth_keepAsset() public {
        // 2,400 shares (~2,448 USDC), strike delivers 1 LST (~1.1 WETH -> ~2,201 USDC).
        uint256 shares = 2400e18;
        MockOption opt = _putOption(lst, _inv(2400e18), shares);
        uint256 need = MockReceipt(opt.receipt()).toConsideration(shares, true);
        uint256 wethCost = _costOf(need, 10, 11, 100);
        uint256 usdcCost = _costOf(wethCost, 1e9, 2, 500);
        uint256 expected = vault.previewRedeem(shares) - usdcCost;

        assertEq(_exercise(holder, opt, shares, _two(lstWeth, wethUsdc), false, expected), expected);
        _assertClean(opt);
    }

    function test_put_twoPools_lstThroughWeth_flippedOrders_keepAsset() public {
        uint256 shares = 2400e18;
        MockOption opt = _putOption(lst, _inv(2400e18), shares);
        uint256 need = MockReceipt(opt.receipt()).toConsideration(shares, true);
        uint256 wethCost = _costOf(need, 10, 11, 100);
        uint256 usdcCost = _costOf(wethCost, 1e9, 2, 500);
        uint256 expected = vault.previewRedeem(shares) - usdcCost;

        assertEq(_exercise(holder, opt, shares, _two(wethLst, usdcWeth), false, expected), expected);
        _assertClean(opt);
    }

    // ---------------------------------------------------------------- happy paths: keepShares = true

    function test_put_onePool_keepShares() public {
        uint256 shares = 5000e18;
        MockOption opt = _putOption(weth, _inv(2500e18), shares);
        uint256 need = MockReceipt(opt.receipt()).toConsideration(shares, true);
        uint256 usdcCost = _costOf(need, 1e9, 2, 500);
        uint256 expectedShares = shares - vault.previewWithdraw(usdcCost);

        uint256 profit = _exercise(holder, opt, shares, _one(wethUsdc), true, expectedShares);
        assertEq(profit, expectedShares);
        _assertClean(opt);
    }

    function test_put_onePool_keepShares_flippedOrder() public {
        uint256 shares = 5000e18;
        MockOption opt = _putOption(weth, _inv(2500e18), shares);
        uint256 need = MockReceipt(opt.receipt()).toConsideration(shares, true);
        uint256 usdcCost = _costOf(need, 1e9, 2, 500);
        uint256 expectedShares = shares - vault.previewWithdraw(usdcCost);

        assertEq(_exercise(holder, opt, shares, _one(usdcWeth), true, expectedShares), expectedShares);
        _assertClean(opt);
    }

    function test_put_twoPools_lstThroughWeth_keepShares() public {
        uint256 shares = 2400e18;
        MockOption opt = _putOption(lst, _inv(2400e18), shares);
        uint256 need = MockReceipt(opt.receipt()).toConsideration(shares, true);
        uint256 wethCost = _costOf(need, 10, 11, 100);
        uint256 usdcCost = _costOf(wethCost, 1e9, 2, 500);
        uint256 expectedShares = shares - vault.previewWithdraw(usdcCost);

        assertEq(_exercise(holder, opt, shares, _two(lstWeth, wethUsdc), true, expectedShares), expectedShares);
        _assertClean(opt);
    }

    function test_put_twoPools_lstThroughWeth_flippedOrders_keepShares() public {
        uint256 shares = 2400e18;
        MockOption opt = _putOption(lst, _inv(2400e18), shares);
        uint256 need = MockReceipt(opt.receipt()).toConsideration(shares, true);
        uint256 wethCost = _costOf(need, 10, 11, 100);
        uint256 usdcCost = _costOf(wethCost, 1e9, 2, 500);
        uint256 expectedShares = shares - vault.previewWithdraw(usdcCost);

        assertEq(_exercise(holder, opt, shares, _two(wethLst, usdcWeth), true, expectedShares), expectedShares);
        _assertClean(opt);
    }

    function test_yieldAccruedVault_keepAsset_and_keepShares() public {
        uint256 shares = 5000e18;
        MockOption optA = _putOption(weth, _inv(2500e18), shares);
        MockOption optB = _putOption(weth, _inv(2500e18), shares);

        // Vault accrues +15% yield after options were written.
        usdc.mint(address(vault), 150_000e6);

        uint256 need = MockReceipt(optA.receipt()).toConsideration(shares, true);
        uint256 cost = _costOf(need, 1e9, 2, 500);

        uint256 expectedUsdc = vault.previewRedeem(shares) - cost;
        assertEq(_exercise(holder, optA, shares, _one(wethUsdc), false, expectedUsdc), expectedUsdc);
        _assertClean(optA);

        uint256 expectedShares = shares - vault.previewWithdraw(cost);
        assertEq(_exercise(holder, optB, shares, _one(wethUsdc), true, expectedShares), expectedShares);
        _assertClean(optB);
    }

    function test_partialAmount_leavesRestWithHolder() public {
        MockOption opt = _putOption(weth, _inv(2500e18), 6000e18);
        _exercise(holder, opt, 2000e18, _one(wethUsdc), false, 1);
        assertEq(opt.balanceOf(holder), 4000e18);
        _exercise(holder, opt, 4000e18, _one(wethUsdc), true, 1);
        assertEq(opt.balanceOf(holder), 0);
        _assertClean(opt);
    }

    function test_secondHolder_sameDeployment() public {
        MockOption a = _putOption(weth, _inv(2500e18), 5000e18);
        MockOption b = _putOptionFor(holder2, weth, _inv(2500e18), 3000e18);
        _grant(holder2);

        uint256 needB = MockReceipt(b.receipt()).toConsideration(3000e18, true);
        uint256 costB = _costOf(needB, 1e9, 2, 500);
        uint256 expectedB = vault.previewRedeem(3000e18) - costB;

        assertEq(_exercise(holder2, b, 3000e18, _one(wethUsdc), false, expectedB), expectedB);
        assertEq(a.balanceOf(holder), 5000e18, "first holder untouched");
        _exercise(holder, a, 5000e18, _one(wethUsdc), true, 1);
        _assertClean(a);
        _assertClean(b);
    }

    function test_zeroProfit_succeedsWhenMinProfitZero() public {
        // Construct an exact breakeven exercise: vault 1:1 (new vault), zero-fee pool at 2,000 USDC/WETH.
        MockERC4626 flatVault = new MockERC4626(usdc, "Flat USDC", "fUSDC", 18);
        MockV3Pool zeroFeePool = _pool(weth, usdc, 2, 1e9, 0);
        MockOption opt = _vaultOptionFor(holder, flatVault, weth, _inv(2000e18), 2000e18);

        assertEq(_exercise(holder, opt, 2000e18, _one(zeroFeePool), false, 0), 0);
        _assertClean(opt);
        assertEq(flatVault.balanceOf(address(ex)), 0);

        MockOption opt2 = _vaultOptionFor(holder, flatVault, weth, _inv(2000e18), 2000e18);
        assertEq(_exercise(holder, opt2, 2000e18, _one(zeroFeePool), true, 0), 0);
        _assertClean(opt2);
        assertEq(flatVault.balanceOf(address(ex)), 0);
    }

    // ---------------------------------------------------------------- fuzz

    function testFuzz_put_onePool_keepAsset(uint256 shares, uint256 k, uint256 extraYield, bool flipped) public {
        shares = bound(shares, 10e18, 500_000e18);
        k = bound(k, 2100e18, 10_000e18);
        extraYield = bound(extraYield, 0, 200_000e6);
        if (extraYield > 0) usdc.mint(address(vault), extraYield);

        MockOption opt = _putOption(weth, _inv(k), shares);
        uint256 need = MockReceipt(opt.receipt()).toConsideration(shares, true);
        uint256 cost = _costOf(need, 1e9, 2, 500);
        uint256 expected = vault.previewRedeem(shares) - cost;

        uint256 profit = _exercise(holder, opt, shares, _one(flipped ? usdcWeth : wethUsdc), false, expected);
        assertEq(profit, expected);
        _assertClean(opt);
    }

    function testFuzz_put_onePool_keepShares(uint256 shares, uint256 k, uint256 extraYield, bool flipped) public {
        shares = bound(shares, 10e18, 500_000e18);
        k = bound(k, 2100e18, 10_000e18);
        extraYield = bound(extraYield, 0, 200_000e6);
        if (extraYield > 0) usdc.mint(address(vault), extraYield);

        MockOption opt = _putOption(weth, _inv(k), shares);
        uint256 need = MockReceipt(opt.receipt()).toConsideration(shares, true);
        uint256 cost = _costOf(need, 1e9, 2, 500);
        uint256 expected = shares - vault.previewWithdraw(cost);

        uint256 profit = _exercise(holder, opt, shares, _one(flipped ? usdcWeth : wethUsdc), true, expected);
        assertEq(profit, expected);
        _assertClean(opt);
    }

    function testFuzz_put_twoPools_keepAsset(uint256 shares, uint256 k, bool flipped) public {
        shares = bound(shares, 10e18, 500_000e18);
        k = bound(k, 2300e18, 10_000e18);

        MockOption opt = _putOption(lst, _inv(k), shares);
        uint256 need = MockReceipt(opt.receipt()).toConsideration(shares, true);
        uint256 cost = _costOf(_costOf(need, 10, 11, 100), 1e9, 2, 500);
        uint256 expected = vault.previewRedeem(shares) - cost;

        address[] memory route = flipped ? _two(wethLst, usdcWeth) : _two(lstWeth, wethUsdc);
        assertEq(_exercise(holder, opt, shares, route, false, expected), expected);
        _assertClean(opt);
    }

    function testFuzz_put_twoPools_keepShares(uint256 shares, uint256 k, bool flipped) public {
        shares = bound(shares, 10e18, 500_000e18);
        k = bound(k, 2300e18, 10_000e18);

        MockOption opt = _putOption(lst, _inv(k), shares);
        uint256 need = MockReceipt(opt.receipt()).toConsideration(shares, true);
        uint256 cost = _costOf(_costOf(need, 10, 11, 100), 1e9, 2, 500);
        uint256 expected = shares - vault.previewWithdraw(cost);

        address[] memory route = flipped ? _two(wethLst, usdcWeth) : _two(lstWeth, wethUsdc);
        assertEq(_exercise(holder, opt, shares, route, true, expected), expected);
        _assertClean(opt);
    }

    // ---------------------------------------------------------------- ERC-4626 validation & reverts

    function test_revert_assetMismatch_wrongVaultAsset() public {
        // Vault's asset is WETH, but the pool asks for USDC.
        MockERC4626 wethVault = new MockERC4626(weth, "Wrapped WETH Vault", "vWETH", 18);
        MockOption opt = _optionFor(holder, wethVault, wbtc, _inv(30e18), true, 30e18);
        vm.prank(holder);
        vm.expectRevert(
            abi.encodeWithSelector(GreekFlashExerciseERC4626.AssetMismatch.selector, address(weth), address(usdc))
        );
        ex.flashExercise(address(opt), 30e18, _one(btcUsdc), false, 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 30e18);
    }

    function test_revert_assetMismatch_routeNotReachingAsset() public {
        // 1-hop LST/WETH pool for a USDC-vault put: pool asks for WETH, vault.asset() is USDC.
        MockOption opt = _putOption(lst, _inv(2400e18), 2400e18);
        vm.prank(holder);
        vm.expectRevert(
            abi.encodeWithSelector(GreekFlashExerciseERC4626.AssetMismatch.selector, address(usdc), address(weth))
        );
        ex.flashExercise(address(opt), 2400e18, _one(lstWeth), false, 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 2400e18);
    }

    function test_revert_invalidVault_zeroAsset() public {
        ZeroAssetVault zeroVault = new ZeroAssetVault();
        MockOption opt = _optionFor(holder, zeroVault, weth, _inv(2500e18), true, 2500e18);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseERC4626.InvalidVault.selector);
        ex.flashExercise(address(opt), 2500e18, _one(wethUsdc), false, 0, block.timestamp);
    }

    function test_revert_nonVaultCollateral() public {
        // Plain ERC-20 USDC collateral has no asset() selector -> reverts cleanly.
        MockOption opt = _optionFor(holder, usdc, weth, _inv(2500e18), true, 2500e6);
        vm.prank(holder);
        vm.expectRevert();
        ex.flashExercise(address(opt), 2500e6, _one(wethUsdc), false, 0, block.timestamp);
    }

    function test_revert_minProfit_keepAsset() public {
        uint256 shares = 5000e18;
        MockOption opt = _putOption(weth, _inv(2500e18), shares);
        uint256 need = MockReceipt(opt.receipt()).toConsideration(shares, true);
        uint256 profit = vault.previewRedeem(shares) - _costOf(need, 1e9, 2, 500);

        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(GreekFlashExerciseERC4626.ProfitBelowMin.selector, profit, profit + 1));
        ex.flashExercise(address(opt), shares, _one(wethUsdc), false, profit + 1, block.timestamp);
        assertEq(opt.balanceOf(holder), shares);
    }

    function test_revert_minProfit_keepShares() public {
        uint256 shares = 5000e18;
        MockOption opt = _putOption(weth, _inv(2500e18), shares);
        uint256 need = MockReceipt(opt.receipt()).toConsideration(shares, true);
        uint256 profit = shares - vault.previewWithdraw(_costOf(need, 1e9, 2, 500));

        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(GreekFlashExerciseERC4626.ProfitBelowMin.selector, profit, profit + 1));
        ex.flashExercise(address(opt), shares, _one(wethUsdc), true, profit + 1, block.timestamp);
        assertEq(opt.balanceOf(holder), shares);
    }

    function test_revert_otm_keepAsset() public {
        // K=1,900 (< 2,000 / 1.02): redeem yields < USDC cost of WETH -> reverts.
        MockOption opt = _putOption(weth, _inv(1900e18), 1900e18);
        vm.prank(holder);
        vm.expectRevert();
        ex.flashExercise(address(opt), 1900e18, _one(wethUsdc), false, 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 1900e18);
    }

    function test_revert_otm_keepShares() public {
        MockOption opt = _putOption(weth, _inv(1900e18), 1900e18);
        vm.prank(holder);
        vm.expectRevert();
        ex.flashExercise(address(opt), 1900e18, _one(wethUsdc), true, 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 1900e18);
    }

    function test_revert_roundingBoundary_keepShares() public {
        // With 1.02 USDC/share and zero-fee 2,000 USDC/WETH pool:
        // Pick shares such that previewRedeem(shares) == 2000e6 - 1 (1 wei short of cost),
        // so previewWithdraw(2000e6) > shares and withdraw reverts cleanly.
        MockV3Pool zeroFeePool = _pool(weth, usdc, 2, 1e9, 0);
        uint256 cost = 2000e6;
        uint256 sharesNeeded = vault.previewWithdraw(cost);
        uint256 oneShort = sharesNeeded - 1;
        // Strike chosen so toConsideration(oneShort, true) == 1e18 WETH -> cost == 2000e6 USDC.
        uint256 strike = (uint256(1e18) * 1e18) / oneShort;
        MockOption opt = _putOption(weth, strike, oneShort);
        assertEq(MockReceipt(opt.receipt()).toConsideration(oneShort, true), 1e18);

        vm.prank(holder);
        vm.expectRevert();
        ex.flashExercise(address(opt), oneShort, _one(zeroFeePool), true, 0, block.timestamp);
        assertEq(opt.balanceOf(holder), oneShort);
    }

    function test_revert_partialFill_firstPool() public {
        // Pool only fills 1 WETH out of 2 WETH needed: reverts (either inside exerciseFor or PartialFill).
        wethUsdc.setMaxOut(1e18);
        MockOption opt = _putOption(weth, _inv(2500e18), 5000e18);
        vm.prank(holder);
        vm.expectRevert();
        ex.flashExercise(address(opt), 5000e18, _one(wethUsdc), false, 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 5000e18);

        // Even if the exerciser held stray WETH covering the shortfall, PartialFill explicitly rejects it.
        weth.mint(address(ex), 1e18);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseERC4626.PartialFill.selector);
        ex.flashExercise(address(opt), 5000e18, _one(wethUsdc), false, 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 5000e18);
    }

    function test_revert_partialFill_secondPool() public {
        wethUsdc.setMaxOut(0.5e18); // needs ~1.1 WETH from second pool
        MockOption opt = _putOption(lst, _inv(2400e18), 2400e18);
        vm.prank(holder);
        vm.expectRevert();
        ex.flashExercise(address(opt), 2400e18, _two(lstWeth, wethUsdc), false, 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 2400e18);

        weth.mint(address(ex), 1e18);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseERC4626.PartialFill.selector);
        ex.flashExercise(address(opt), 2400e18, _two(lstWeth, wethUsdc), false, 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 2400e18);
    }

    // ---------------------------------------------------------------- security invariants

    function test_revert_noGrant() public {
        MockOption opt = _putOptionFor(holder2, weth, _inv(2500e18), 5000e18);
        vm.prank(holder2);
        vm.expectRevert(MockOption.Unauthorized.selector);
        ex.flashExercise(address(opt), 5000e18, _one(wethUsdc), false, 0, block.timestamp);
    }

    function test_revert_cannotExerciseAnotherHoldersOptions() public {
        MockOption opt = _putOption(weth, _inv(2500e18), 5000e18);
        _grant(attacker);
        vm.prank(attacker);
        vm.expectRevert();
        ex.flashExercise(address(opt), 5000e18, _one(wethUsdc), false, 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 5000e18);
    }

    function test_revert_rewrittenContext_cannotExerciseAnotherHolder() public {
        // Hostile pool pays the WETH strike and calls back with c.holder rewritten to `holder`.
        MockOption opt = _putOption(weth, _inv(2500e18), 5000e18);
        RewritingPool4626 evil = new RewritingPool4626(address(weth), address(usdc), holder);
        weth.mint(address(evil), 10e18);
        vm.prank(attacker);
        vm.expectRevert(GreekFlashExerciseERC4626.Unauthorized.selector);
        ex.flashExercise(address(opt), 5000e18, _one(MockV3Pool(address(evil))), false, 0, block.timestamp);
        assertEq(opt.balanceOf(holder), 5000e18);
        assertEq(usdc.balanceOf(address(evil)), 0);
    }

    function test_revert_reentered() public {
        ReenteringPool4626 bad = new ReenteringPool4626(address(weth), address(usdc));
        MockOption opt = _putOption(weth, _inv(2500e18), 5000e18);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseERC4626.Reentered.selector);
        ex.flashExercise(address(opt), 5000e18, _one(MockV3Pool(address(bad))), false, 0, block.timestamp);
    }

    function test_reenteringVault_refusedAtBothEntryPoints_keepAsset() public {
        ReenteringVault hook = new ReenteringVault(usdc);
        usdc.mint(address(this), 1_000_000e6);
        usdc.approve(address(hook), 1_000_000e6);
        hook.deposit(1_000_000e6, address(this));

        uint256 shares = 5000e18;
        MockOption opt = _vaultOptionFor(holder, hook, weth, _inv(2500e18), shares);
        address[] memory route = _one(wethUsdc);
        uint256 strike = MockReceipt(opt.receipt()).toConsideration(shares, true);
        bytes memory data = _ctx(opt, shares, strike, route, false);
        hook.arm(ex, address(opt), shares, route, false, data);

        uint256 cost = _costOf(strike, 1e9, 2, 500);
        uint256 expected = hook.previewRedeem(shares) - cost;
        assertEq(_exercise(holder, opt, shares, route, false, expected), expected);
        // Vault _move runs on collateral delivery + redeem() hook runs during redeem.
        assertEq(hook.attempts(), 2);
        assertEq(hook.refused(), hook.attempts());
    }

    function test_reenteringVault_refusedAtBothEntryPoints_keepShares() public {
        ReenteringVault hook = new ReenteringVault(usdc);
        usdc.mint(address(this), 1_000_000e6);
        usdc.approve(address(hook), 1_000_000e6);
        hook.deposit(1_000_000e6, address(this));

        uint256 shares = 5000e18;
        MockOption opt = _vaultOptionFor(holder, hook, weth, _inv(2500e18), shares);
        address[] memory route = _one(wethUsdc);
        uint256 strike = MockReceipt(opt.receipt()).toConsideration(shares, true);
        bytes memory data = _ctx(opt, shares, strike, route, true);
        hook.arm(ex, address(opt), shares, route, true, data);

        uint256 cost = _costOf(strike, 1e9, 2, 500);
        uint256 expected = shares - hook.previewWithdraw(cost);
        assertEq(_exercise(holder, opt, shares, route, true, expected), expected);
        // Collateral delivery + withdraw() hook + profit share transfer to holder.
        assertEq(hook.attempts(), 3);
        assertEq(hook.refused(), hook.attempts());
    }

    function test_reenteringAsset_refusedAtBothEntryPoints() public {
        ReenteringAssetToken hookAsset = new ReenteringAssetToken("Hook", "HOOK", 6);
        MockERC4626 hookVault = new MockERC4626(hookAsset, "Hook Vault", "hUSDC", 18);
        hookAsset.mint(address(this), 1_000_000e6);
        hookAsset.approve(address(hookVault), 1_000_000e6);
        hookVault.deposit(1_000_000e6, address(this));

        MockV3Pool pool = _pool(weth, hookAsset, 2, 1e9, 500);
        uint256 shares = 5000e18;
        MockOption opt = _vaultOptionFor(holder, hookVault, weth, _inv(2500e18), shares);
        address[] memory route = _one(pool);
        uint256 strike = MockReceipt(opt.receipt()).toConsideration(shares, true);
        hookAsset.arm(
            ex,
            address(opt),
            shares,
            route,
            false,
            abi.encode(
                GreekFlashExerciseERC4626.Ctx(
                    holder,
                    address(opt),
                    shares,
                    strike,
                    route,
                    false,
                    address(hookVault),
                    address(weth),
                    address(hookAsset)
                )
            )
        );

        uint256 cost = _costOf(strike, 1e9, 2, 500);
        uint256 expected = hookVault.previewRedeem(shares) - cost;
        assertEq(_exercise(holder, opt, shares, route, false, expected), expected);
        // redeem transfer to exerciser + pool repayment + profit transfer to holder.
        assertEq(hookAsset.attempts(), 3);
        assertEq(hookAsset.refused(), hookAsset.attempts());
    }

    function test_revert_bothDeltasOwed() public {
        BothOwedPool4626 bad = new BothOwedPool4626(address(weth), address(usdc));
        MockOption opt = _putOption(weth, _inv(2500e18), 5000e18);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseERC4626.BadRoute.selector);
        ex.flashExercise(address(opt), 5000e18, _one(MockV3Pool(address(bad))), false, 0, block.timestamp);
    }

    function test_silentPool_exercisesNothing_lateCallbackRefused() public {
        SilentPool4626 silent = new SilentPool4626(address(weth), address(usdc));
        MockOption opt = _putOption(weth, _inv(2500e18), 5000e18);
        address[] memory route = _one(MockV3Pool(address(silent)));
        vm.prank(holder);
        assertEq(ex.flashExercise(address(opt), 5000e18, route, false, 0, block.timestamp), 0);
        assertEq(opt.balanceOf(holder), 5000e18);

        uint256 strike = MockReceipt(opt.receipt()).toConsideration(5000e18, true);
        bytes memory data = _ctx(opt, 5000e18, strike, route, false);
        vm.expectRevert(GreekFlashExerciseERC4626.Unauthorized.selector);
        silent.late(address(ex), data);
    }

    function test_revert_callbackSpoof_directCall() public {
        vm.prank(attacker);
        vm.expectRevert(GreekFlashExerciseERC4626.Unauthorized.selector);
        ex.uniswapV3SwapCallback(1, -1, "");
    }

    function test_revert_callbackSpoof_fromRealPoolOutsideOurCall() public {
        vm.prank(address(wethUsdc));
        vm.expectRevert(GreekFlashExerciseERC4626.Unauthorized.selector);
        ex.uniswapV3SwapCallback(1, -1, "");
    }

    function test_revert_callbackSpoof_strayCallerDuringOurCall() public {
        StrayCallerPool4626 bad = new StrayCallerPool4626(address(weth), address(usdc));
        MockOption opt = _putOption(weth, _inv(2500e18), 5000e18);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseERC4626.Unauthorized.selector);
        ex.flashExercise(address(opt), 5000e18, _one(MockV3Pool(address(bad))), false, 0, block.timestamp);
    }

    function test_revert_callbackReplay_samePoolTwice() public {
        wethUsdc.setReplay(true);
        MockOption opt = _putOption(weth, _inv(2500e18), 5000e18);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseERC4626.Unauthorized.selector);
        ex.flashExercise(address(opt), 5000e18, _one(wethUsdc), false, 0, block.timestamp);
    }

    function test_revert_deadline() public {
        MockOption opt = _putOption(weth, _inv(2500e18), 5000e18);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseERC4626.DeadlinePassed.selector);
        ex.flashExercise(address(opt), 5000e18, _one(wethUsdc), false, 0, block.timestamp - 1);
    }

    function test_revert_zeroAmount() public {
        MockOption opt = _putOption(weth, _inv(2500e18), 5000e18);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseERC4626.BadAmount.selector);
        ex.flashExercise(address(opt), 0, _one(wethUsdc), false, 0, block.timestamp);
    }

    function test_revert_routeLength_and_reversedTwoPoolRoute() public {
        MockOption opt = _putOption(lst, _inv(2400e18), 2400e18);
        vm.startPrank(holder);
        vm.expectRevert(GreekFlashExerciseERC4626.BadRoute.selector);
        ex.flashExercise(address(opt), 2400e18, new address[](0), false, 0, block.timestamp);
        vm.expectRevert(GreekFlashExerciseERC4626.BadRoute.selector);
        ex.flashExercise(address(opt), 2400e18, new address[](3), false, 0, block.timestamp);
        vm.expectRevert(GreekFlashExerciseERC4626.BadRoute.selector);
        ex.flashExercise(address(opt), 2400e18, _two(lstWeth, lstWeth), false, 0, block.timestamp);
        // Reversed order: pools[0] is WETH/USDC, which doesn't trade LST.
        vm.expectRevert(GreekFlashExerciseERC4626.BadRoute.selector);
        ex.flashExercise(address(opt), 2400e18, _two(wethUsdc, lstWeth), false, 0, block.timestamp);
        vm.stopPrank();
    }

    function test_revert_untrustedFactory() public {
        MockGreekFactory other = new MockGreekFactory();
        MockOption opt = other.create(vault, weth, _inv(2500e18), true, EXPIRY, WINDOW);
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseERC4626.UntrustedOption.selector);
        ex.flashExercise(address(opt), 1e18, _one(wethUsdc), false, 0, block.timestamp);
    }

    function test_revert_receiptNotFromFactory() public {
        MockReceipt r = new MockReceipt(address(factory), vault, weth, _inv(2500e18));
        MockOption opt = new MockOption(address(factory), r, true, EXPIRY, EXPIRY + WINDOW);
        r.setOption(address(opt));
        vm.prank(holder);
        vm.expectRevert(GreekFlashExerciseERC4626.UntrustedOption.selector);
        ex.flashExercise(address(opt), 1e18, _one(wethUsdc), false, 0, block.timestamp);
    }

    function test_revert_beforeExpiry() public {
        MockOption opt = _putOption(weth, _inv(2500e18), 5000e18);
        vm.warp(EXPIRY - 1);
        vm.prank(holder);
        vm.expectRevert(MockOption.InvalidExercise.selector);
        ex.flashExercise(address(opt), 5000e18, _one(wethUsdc), false, 0, block.timestamp);
    }

    // ---------------------------------------------------------------- helpers

    function _pool(MockERC20 t0, MockERC20 t1, uint256 n, uint256 d, uint256 fee) internal returns (MockV3Pool p) {
        p = new MockV3Pool(address(t0), address(t1), n, d, fee);
        t0.mint(address(p), 1e30);
        t1.mint(address(p), 1e30);
    }

    function _putOption(MockERC20 cons, uint256 strike, uint256 shares) internal returns (MockOption) {
        return _putOptionFor(holder, cons, strike, shares);
    }

    function _putOptionFor(address to, MockERC20 cons, uint256 strike, uint256 shares) internal returns (MockOption) {
        return _optionFor(to, vault, cons, strike, true, shares);
    }

    function _vaultOptionFor(address to, MockERC4626 v, MockERC20 cons, uint256 strike, uint256 shares)
        internal
        returns (MockOption opt)
    {
        vm.warp(EXPIRY - 1 days);
        opt = factory.create(v, cons, strike, true, EXPIRY, WINDOW);
        MockERC20 a = v.underlying();
        uint256 assetsNeeded = v.previewRedeem(shares) + 1;
        while (v.previewDeposit(assetsNeeded) < shares) assetsNeeded += 1;
        a.mint(writer, assetsNeeded);
        vm.startPrank(writer);
        a.approve(address(v), assetsNeeded);
        v.deposit(assetsNeeded, writer);
        v.approve(address(opt), shares);
        opt.write(to, shares);
        vm.stopPrank();
        vm.warp(EXPIRY + 300);
    }

    function _optionFor(address to, MockERC20 coll, MockERC20 cons, uint256 strike, bool isPut, uint256 shares)
        internal
        returns (MockOption opt)
    {
        if (address(coll) == address(vault)) return _vaultOptionFor(to, vault, cons, strike, shares);
        vm.warp(EXPIRY - 1 days);
        opt = factory.create(coll, cons, strike, isPut, EXPIRY, WINDOW);
        coll.mint(writer, shares);
        vm.startPrank(writer);
        coll.approve(address(opt), shares);
        opt.write(to, shares);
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

    function _grant(address who) internal {
        vm.prank(who);
        factory.addPermissions(address(ex), PERM_EXERCISE);
    }

    function _exercise(
        address who,
        MockOption opt,
        uint256 shares,
        address[] memory route,
        bool keepShares,
        uint256 minProfit
    ) internal returns (uint256 profit) {
        MockERC20 keep = MockERC20(keepShares ? opt.collateral() : MockERC4626(opt.collateral()).asset());
        MockERC20 other = MockERC20(keepShares ? MockERC4626(opt.collateral()).asset() : opt.collateral());

        uint256 keepBefore = keep.balanceOf(who);
        uint256 otherBefore = other.balanceOf(who);

        vm.prank(who);
        profit = ex.flashExercise(address(opt), shares, route, keepShares, minProfit, block.timestamp);

        assertEq(keep.balanceOf(who) - keepBefore, profit, "caller received profit in kept token");
        assertEq(other.balanceOf(who), otherBefore, "nothing of other token received");
        assertGe(profit, minProfit);
    }

    function _costOf(uint256 out, uint256 pn, uint256 pd, uint256 fee) internal pure returns (uint256) {
        return _divUp(_divUp(out * pd, pn) * 1e6, 1e6 - fee);
    }

    function _divUp(uint256 a, uint256 b) internal pure returns (uint256) {
        return (a + b - 1) / b;
    }

    function _assertClean(MockOption opt) internal view {
        address e = address(ex);
        assertEq(usdc.balanceOf(e), 0, "usdc left");
        assertEq(vault.balanceOf(e), 0, "vault shares left");
        assertEq(weth.balanceOf(e), 0, "weth left");
        assertEq(wbtc.balanceOf(e), 0, "wbtc left");
        assertEq(lst.balanceOf(e), 0, "lst left");
        assertEq(opt.balanceOf(e), 0, "options left");
        assertEq(MockERC20(opt.consideration()).allowance(e, address(factory)), 0, "factory allowance left");
    }

    function _ctx(MockOption opt, uint256 amount, uint256 strike, address[] memory route, bool keepShares)
        internal
        view
        returns (bytes memory)
    {
        return abi.encode(
            GreekFlashExerciseERC4626.Ctx(
                holder,
                address(opt),
                amount,
                strike,
                route,
                keepShares,
                opt.collateral(),
                opt.consideration(),
                address(usdc)
            )
        );
    }

    function _inv(uint256 k) internal pure returns (uint256) {
        return uint256(1e36) / k;
    }
}

// ---------------------------------------------------------------- adversarial mocks

contract ZeroAssetVault is MockERC20 {
    constructor() MockERC20("Zero", "ZERO", 18) {}

    function asset() external pure returns (address) {
        return address(0);
    }
}

contract PoolStub4626 {
    address public immutable token0;
    address public immutable token1;

    constructor(address t0, address t1) {
        (token0, token1) = (t0, t1);
    }
}

contract StrayCallerPool4626 is PoolStub4626 {
    Stray4626 immutable stray = new Stray4626();

    constructor(address t0, address t1) PoolStub4626(t0, t1) {}

    function swap(address to, bool, int256, uint160, bytes calldata data) external returns (int256, int256) {
        stray.poke(to, data);
        return (0, 0);
    }
}

contract Stray4626 {
    function poke(address ex, bytes calldata data) external {
        GreekFlashExerciseERC4626(ex).uniswapV3SwapCallback(1, -1, data);
    }
}

/// Pays the strike consideration and calls back with `c.holder` rewritten to `victim`.
contract RewritingPool4626 is PoolStub4626 {
    address immutable victim;

    constructor(address t0, address t1, address v) PoolStub4626(t0, t1) {
        victim = v;
    }

    function swap(address to, bool, int256, uint160, bytes calldata data) external returns (int256, int256) {
        GreekFlashExerciseERC4626.Ctx memory c = abi.decode(data, (GreekFlashExerciseERC4626.Ctx));
        c.holder = victim;
        require(MockERC20(token0).transfer(to, c.strike));
        (int256 a0, int256 a1) = (-int256(c.strike), int256(1e6));
        GreekFlashExerciseERC4626(to).uniswapV3SwapCallback(a0, a1, abi.encode(c));
        return (a0, a1);
    }
}

/// Calls flashExercise again from inside its swap.
contract ReenteringPool4626 is PoolStub4626 {
    constructor(address t0, address t1) PoolStub4626(t0, t1) {}

    function swap(address to, bool, int256, uint160, bytes calldata data) external returns (int256, int256) {
        GreekFlashExerciseERC4626.Ctx memory c = abi.decode(data, (GreekFlashExerciseERC4626.Ctx));
        GreekFlashExerciseERC4626(to).flashExercise(c.option, c.amount, c.pools, c.keepShares, 0, block.timestamp);
        return (0, 0);
    }
}

/// Calls back claiming it is owed both tokens.
contract BothOwedPool4626 is PoolStub4626 {
    constructor(address t0, address t1) PoolStub4626(t0, t1) {}

    function swap(address to, bool, int256, uint160, bytes calldata data) external returns (int256, int256) {
        GreekFlashExerciseERC4626(to).uniswapV3SwapCallback(1, 1, data);
        return (0, 0);
    }
}

/// Reports a full exact-out fill of token0 without calling back; can call back later.
contract SilentPool4626 is PoolStub4626 {
    constructor(address t0, address t1) PoolStub4626(t0, t1) {}

    function swap(address, bool, int256 amountSpecified, uint160, bytes calldata)
        external
        pure
        returns (int256, int256)
    {
        return (amountSpecified, 0);
    }

    function late(address ex, bytes calldata data) external {
        GreekFlashExerciseERC4626(ex).uniswapV3SwapCallback(1, -1, data);
    }
}

/// ERC-4626 vault that attempts reentrancy on both entry points inside transfer, withdraw, and redeem.
contract ReenteringVault is MockERC4626 {
    GreekFlashExerciseERC4626 ex;
    address option;
    uint256 amount;
    address[] pools;
    bool keepShares;
    bytes data;
    uint256 public attempts;
    uint256 public refused;

    constructor(MockERC20 asset_) MockERC4626(asset_, "Reenter Vault", "rUSDC", 18) {}

    function arm(
        GreekFlashExerciseERC4626 ex_,
        address option_,
        uint256 amount_,
        address[] memory pools_,
        bool keepShares_,
        bytes memory data_
    ) external {
        (ex, option, amount, pools, keepShares, data) = (ex_, option_, amount_, pools_, keepShares_, data_);
    }

    function _probe() private {
        if (address(ex) == address(0)) return;
        ++attempts;
        bool lockHeld;
        bool callbackClosed;
        try ex.flashExercise(option, amount, pools, keepShares, 0, block.timestamp) {}
        catch (bytes memory err) {
            lockHeld = bytes4(err) == GreekFlashExerciseERC4626.Reentered.selector;
        }
        try ex.uniswapV3SwapCallback(1, -1, data) {}
        catch (bytes memory err) {
            callbackClosed = bytes4(err) == GreekFlashExerciseERC4626.Unauthorized.selector;
        }
        if (lockHeld && callbackClosed) ++refused;
    }

    function _move(address from, address to, uint256 value) internal override {
        _probe();
        super._move(from, to, value);
    }

    function withdraw(uint256 assets, address receiver, address owner) public override returns (uint256 shares) {
        _probe();
        return super.withdraw(assets, receiver, owner);
    }

    function redeem(uint256 shares, address receiver, address owner) public override returns (uint256 assets) {
        _probe();
        return super.redeem(shares, receiver, owner);
    }
}

/// Asset ERC-20 that attempts reentrancy on both entry points inside every transfer.
contract ReenteringAssetToken is MockERC20 {
    GreekFlashExerciseERC4626 ex;
    address option;
    uint256 amount;
    address[] pools;
    bool keepShares;
    bytes data;
    uint256 public attempts;
    uint256 public refused;

    constructor(string memory n, string memory s, uint8 d) MockERC20(n, s, d) {}

    function arm(
        GreekFlashExerciseERC4626 ex_,
        address option_,
        uint256 amount_,
        address[] memory pools_,
        bool keepShares_,
        bytes memory data_
    ) external {
        (ex, option, amount, pools, keepShares, data) = (ex_, option_, amount_, pools_, keepShares_, data_);
    }

    function _move(address from, address to, uint256 value) internal override {
        if (address(ex) != address(0)) {
            ++attempts;
            bool lockHeld;
            bool callbackClosed;
            try ex.flashExercise(option, amount, pools, keepShares, 0, block.timestamp) {}
            catch (bytes memory err) {
                lockHeld = bytes4(err) == GreekFlashExerciseERC4626.Reentered.selector;
            }
            try ex.uniswapV3SwapCallback(1, -1, data) {}
            catch (bytes memory err) {
                callbackClosed = bytes4(err) == GreekFlashExerciseERC4626.Unauthorized.selector;
            }
            if (lockHeld && callbackClosed) ++refused;
        }
        super._move(from, to, value);
    }
}
