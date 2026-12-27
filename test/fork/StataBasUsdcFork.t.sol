// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {GreekFlashExerciseERC4626} from "../../src/GreekFlashExerciseERC4626.sol";
import {V3Quoter} from "../../src/V3Quoter.sol";

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function allowance(address, address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

interface IStataToken is IERC20 {
    function asset() external view returns (address);
    function aToken() external view returns (address);
    // forge-lint: disable-next-line(mixed-case-function)
    function POOL() external view returns (address);
    function decimals() external view returns (uint8);
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function deposit(uint256 assets, address receiver, uint16 referralCode, bool depositToAave)
        external
        returns (uint256 shares);
    function previewRedeem(uint256 shares) external view returns (uint256 assets);
    function previewWithdraw(uint256 assets) external view returns (uint256 shares);
}

interface IAavePool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
}

interface IGreekFactory {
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
    function addPermissions(address operator, uint256 mask) external;
}

interface IGreekOption is IERC20 {
    error Unauthorized();

    function mint(uint256 amount) external;
    function receipt() external view returns (address);
}

interface IReceipt {
    function toConsideration(uint256 amount, bool roundUp) external view returns (uint256);
}

/// End-to-end Base mainnet fork test exercising real Aave V3 Base stataBasUSDC (StaticATokenLM, 6 dec,
/// ERC-4626 wrapper of aBasUSDC, asset = Base USDC) puts against live Aerodrome Slipstream pools and
/// the real Greek v1.4 & v1.3 factories. Skips itself when ALCHEMY_API_KEY is unset.
contract StataBasUsdcForkTest is Test {
    // Pinned Base block where stataBasUSDC, Greek Factory v1.4, and Aerodrome pools are all live.
    uint256 constant FORK_BLOCK = 75_800_000;

    address constant FACTORY_V14 = 0x999999999999c45B20e740009ae8Aa33ddc50d55;
    address constant FACTORY_V13 = 0x9999999999906A9a5B3CFB1151Ac6812B3042191;
    uint256 constant PERM_EXERCISE = 1 << 4;

    address constant STATA_BAS_USDC = 0x4EA71A20e655794051D1eE8b6e4A3269B13ccaCc;
    address constant A_BAS_USDC = 0x4e65fE4DbA92790696d040ac24Aa414708F5c0AB;
    address constant AAVE_POOL = 0xA238Dd80C259a72e81d7e4664a9801593F98d1c5;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant CBETH = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;

    // Aerodrome Slipstream routes/base.json pools
    address constant WETH_USDC = 0x4A7af46bC8aBc00048c6c7920a1488DAF568366c;
    address constant CBETH_WETH = 0x03bf20662F76312aEc31EF28d4a024E1ECa108Af;

    GreekFlashExerciseERC4626 ex;
    V3Quoter q;
    address holder = makeAddr("holder");
    address writer = makeAddr("writer");
    address attacker = makeAddr("attacker");
    uint40 expiry;

    function setUp() public {
        if (bytes(vm.envOr("ALCHEMY_API_KEY", string(""))).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork("base", FORK_BLOCK);
        ex = new GreekFlashExerciseERC4626(FACTORY_V14);
        q = new V3Quoter();
        expiry = uint40(block.timestamp + 1 days);

        assertEq(IStataToken(STATA_BAS_USDC).asset(), USDC, "stataBasUSDC asset is USDC");
        assertEq(IStataToken(STATA_BAS_USDC).aToken(), A_BAS_USDC, "stataBasUSDC wraps aBasUSDC");
        assertEq(IStataToken(STATA_BAS_USDC).POOL(), AAVE_POOL, "stataBasUSDC uses Aave V3 Base pool");
        assertEq(IStataToken(STATA_BAS_USDC).decimals(), 6, "stataBasUSDC has 6 decimals");

        vm.prank(holder);
        IGreekFactory(FACTORY_V14).addPermissions(address(ex), PERM_EXERCISE);
    }

    function test_fork_stataBasUsdc_wethPut_keepAsset() public {
        // WETH is ~$1,578 at block 75,800,000; 1 stataBasUSDC ~= 1.15945 USDC.
        // Deposit 5,000 USDC into stataBasUSDC and write a deep ITM put with strike 2,200 stataBasUSDC
        // shares per WETH (~$2,550/WETH effective strike).
        (address opt, uint256 shares) = _writeStataPut(FACTORY_V14, WETH, uint256(1e36) / 2200e18, 5000e6);
        vm.warp(expiry + 300);

        uint256 need = IReceipt(IGreekOption(opt).receipt()).toConsideration(shares, true);
        // forge-lint: disable-next-line(unsafe-typecast)
        (, uint256 quotedUsdc) = q.quote(WETH_USDC, USDC, -int256(need));
        uint256 expectedProfit = IStataToken(STATA_BAS_USDC).previewRedeem(shares) - quotedUsdc;
        assertGt(expectedProfit, 1500e6, "meaningful ITM profit in USDC");

        uint256 usdcBefore = IERC20(USDC).balanceOf(holder);
        uint256 sharesBefore = IERC20(STATA_BAS_USDC).balanceOf(holder);

        vm.prank(holder);
        uint256 g = gasleft();
        uint256 profit = ex.flashExercise(opt, shares, _one(WETH_USDC), false, expectedProfit, block.timestamp + 120);
        emit log_named_uint("stataBasUSDC WETH put (keepAsset) gas", g - gasleft());
        emit log_named_uint("profit (raw USDC)", profit);

        assertEq(profit, expectedProfit, "profit equals previewRedeem(shares) minus quoted USDC cost");
        assertEq(IERC20(USDC).balanceOf(holder) - usdcBefore, profit);
        assertEq(IERC20(STATA_BAS_USDC).balanceOf(holder), sharesBefore, "no shares left over");
        assertEq(IERC20(opt).balanceOf(holder), 0, "options burned");
        _assertClean(FACTORY_V14, opt, WETH);
    }

    function test_fork_stataBasUsdc_wethPut_keepShares() public {
        (address opt, uint256 shares) = _writeStataPut(FACTORY_V14, WETH, uint256(1e36) / 2200e18, 5000e6);
        vm.warp(expiry + 300);

        uint256 need = IReceipt(IGreekOption(opt).receipt()).toConsideration(shares, true);
        // forge-lint: disable-next-line(unsafe-typecast)
        (, uint256 quotedUsdc) = q.quote(WETH_USDC, USDC, -int256(need));
        uint256 expectedShares = shares - IStataToken(STATA_BAS_USDC).previewWithdraw(quotedUsdc);
        assertGt(expectedShares, 1300e6, "meaningful ITM profit in stataBasUSDC shares");

        uint256 usdcBefore = IERC20(USDC).balanceOf(holder);
        uint256 sharesBefore = IERC20(STATA_BAS_USDC).balanceOf(holder);

        vm.prank(holder);
        uint256 g = gasleft();
        uint256 profit = ex.flashExercise(opt, shares, _one(WETH_USDC), true, expectedShares, block.timestamp + 120);
        emit log_named_uint("stataBasUSDC WETH put (keepShares) gas", g - gasleft());
        emit log_named_uint("profit (raw stataBasUSDC)", profit);

        assertEq(profit, expectedShares, "profit equals shares minus previewWithdraw(quotedUsdc)");
        assertEq(IERC20(STATA_BAS_USDC).balanceOf(holder) - sharesBefore, profit);
        assertEq(IERC20(USDC).balanceOf(holder), usdcBefore, "no USDC returned when keeping shares");
        assertEq(IERC20(opt).balanceOf(holder), 0, "options burned");
        _assertClean(FACTORY_V14, opt, WETH);
    }

    function test_fork_stataBasUsdc_wrappedABasUsdc_wethPut_bothModes() public {
        // Writer already holds real aBasUSDC (supplied to Aave V3 Base), wraps it via
        // stataBasUSDC.deposit(amount, writer, 0, false), and writes a put exercised half in
        // keepAsset mode and half in keepShares mode.
        (address opt, uint256 totalShares) =
            _writeStataPutFromAToken(FACTORY_V14, WETH, uint256(1e36) / 2200e18, 10_000e6);
        uint256 half = totalShares / 2;
        uint256 rest = totalShares - half;
        vm.warp(expiry + 300);

        // Mode 1: keepAsset (USDC profit) on first half
        {
            uint256 need = IReceipt(IGreekOption(opt).receipt()).toConsideration(half, true);
            // forge-lint: disable-next-line(unsafe-typecast)
            (, uint256 quotedUsdc) = q.quote(WETH_USDC, USDC, -int256(need));
            uint256 expectedUsdc = IStataToken(STATA_BAS_USDC).previewRedeem(half) - quotedUsdc;

            uint256 usdcBefore = IERC20(USDC).balanceOf(holder);
            vm.prank(holder);
            uint256 profit = ex.flashExercise(opt, half, _one(WETH_USDC), false, expectedUsdc, block.timestamp + 120);
            assertEq(profit, expectedUsdc, "wrapped aBasUSDC keepAsset profit exact");
            assertEq(IERC20(USDC).balanceOf(holder) - usdcBefore, profit);
            assertEq(IERC20(opt).balanceOf(holder), rest, "remaining options kept");
            _assertClean(FACTORY_V14, opt, WETH);
        }

        // Mode 2: keepShares (stataBasUSDC profit) on second half
        {
            uint256 need = IReceipt(IGreekOption(opt).receipt()).toConsideration(rest, true);
            // forge-lint: disable-next-line(unsafe-typecast)
            (, uint256 quotedUsdc) = q.quote(WETH_USDC, USDC, -int256(need));
            uint256 expectedShares = rest - IStataToken(STATA_BAS_USDC).previewWithdraw(quotedUsdc);

            uint256 sharesBefore = IERC20(STATA_BAS_USDC).balanceOf(holder);
            vm.prank(holder);
            uint256 profit = ex.flashExercise(opt, rest, _one(WETH_USDC), true, expectedShares, block.timestamp + 120);
            assertEq(profit, expectedShares, "wrapped aBasUSDC keepShares profit exact");
            assertEq(IERC20(STATA_BAS_USDC).balanceOf(holder) - sharesBefore, profit);
            assertEq(IERC20(opt).balanceOf(holder), 0, "all options burned");
            _assertClean(FACTORY_V14, opt, WETH);
        }
    }

    function test_fork_stataBasUsdc_cbEthPut_twoPools_keepAsset() public {
        address[] memory route = _two(CBETH_WETH, WETH_USDC);
        (address opt, uint256 shares) = _writeStataPut(FACTORY_V14, CBETH, uint256(1e36) / 2200e18, 5000e6);
        vm.warp(expiry + 300);

        uint256 need = IReceipt(IGreekOption(opt).receipt()).toConsideration(shares, true);
        // forge-lint: disable-next-line(unsafe-typecast)
        (, uint256 wethOwed) = q.quote(CBETH_WETH, WETH, -int256(need));
        // forge-lint: disable-next-line(unsafe-typecast)
        (, uint256 usdcOwed) = q.quote(WETH_USDC, USDC, -int256(wethOwed));
        uint256 expectedUsdc = IStataToken(STATA_BAS_USDC).previewRedeem(shares) - usdcOwed;
        assertGt(expectedUsdc, 1000e6, "meaningful ITM cbETH put profit in USDC");

        uint256 usdcBefore = IERC20(USDC).balanceOf(holder);
        vm.prank(holder);
        uint256 g = gasleft();
        uint256 profit = ex.flashExercise(opt, shares, route, false, expectedUsdc, block.timestamp + 120);
        emit log_named_uint("stataBasUSDC cbETH put 2-hop (keepAsset) gas", g - gasleft());
        emit log_named_uint("profit (raw USDC)", profit);
        assertEq(profit, expectedUsdc);
        assertEq(IERC20(USDC).balanceOf(holder) - usdcBefore, profit);
        _assertClean(FACTORY_V14, opt, CBETH);
    }

    function test_fork_stataBasUsdc_cbEthPut_twoPools_keepShares() public {
        address[] memory route = _two(CBETH_WETH, WETH_USDC);
        (address opt, uint256 shares) = _writeStataPut(FACTORY_V14, CBETH, uint256(1e36) / 2200e18, 5000e6);
        vm.warp(expiry + 300);

        uint256 need = IReceipt(IGreekOption(opt).receipt()).toConsideration(shares, true);
        // forge-lint: disable-next-line(unsafe-typecast)
        (, uint256 wethOwed) = q.quote(CBETH_WETH, WETH, -int256(need));
        // forge-lint: disable-next-line(unsafe-typecast)
        (, uint256 usdcOwed) = q.quote(WETH_USDC, USDC, -int256(wethOwed));
        uint256 expectedShares = shares - IStataToken(STATA_BAS_USDC).previewWithdraw(usdcOwed);
        assertGt(expectedShares, 900e6, "meaningful ITM cbETH put profit in stataBasUSDC shares");

        uint256 sharesBefore = IERC20(STATA_BAS_USDC).balanceOf(holder);
        vm.prank(holder);
        uint256 g = gasleft();
        uint256 profit = ex.flashExercise(opt, shares, route, true, expectedShares, block.timestamp + 120);
        emit log_named_uint("stataBasUSDC cbETH put 2-hop (keepShares) gas", g - gasleft());
        emit log_named_uint("profit (raw stataBasUSDC)", profit);
        assertEq(profit, expectedShares);
        assertEq(IERC20(STATA_BAS_USDC).balanceOf(holder) - sharesBefore, profit);
        _assertClean(FACTORY_V14, opt, CBETH);
    }

    function test_fork_stataBasUsdc_worksWithV13Factory() public {
        GreekFlashExerciseERC4626 ex13 = new GreekFlashExerciseERC4626(FACTORY_V13);
        vm.prank(holder);
        IGreekFactory(FACTORY_V13).addPermissions(address(ex13), PERM_EXERCISE);

        (address opt, uint256 shares) = _writeStataPut(FACTORY_V13, WETH, uint256(1e36) / 2200e18, 5000e6);
        vm.warp(expiry + 300);
        uint256 need = IReceipt(IGreekOption(opt).receipt()).toConsideration(shares, true);
        // forge-lint: disable-next-line(unsafe-typecast)
        (, uint256 quotedUsdc) = q.quote(WETH_USDC, USDC, -int256(need));
        uint256 expectedProfit = IStataToken(STATA_BAS_USDC).previewRedeem(shares) - quotedUsdc;

        vm.prank(holder);
        uint256 profit = ex13.flashExercise(opt, shares, _one(WETH_USDC), false, expectedProfit, block.timestamp + 120);
        assertEq(profit, expectedProfit);
        assertEq(IERC20(USDC).balanceOf(address(ex13)), 0);
        assertEq(IERC20(STATA_BAS_USDC).balanceOf(address(ex13)), 0);
        assertEq(IERC20(WETH).allowance(address(ex13), FACTORY_V13), 0);
    }

    function test_fork_stataBasUsdc_otmAndSecurityChecks() public {
        // OTM put (strike 1,000 shares/WETH ~= $1,159 < ~$1,578 spot) reverts in both modes.
        (address otm, uint256 otmShares) = _writeStataPut(FACTORY_V14, WETH, uint256(1e36) / 1000e18, 2000e6);
        (address itm, uint256 itmShares) = _writeStataPut(FACTORY_V14, WETH, uint256(1e36) / 2200e18, 5000e6);
        (address cbEthPut, uint256 cbShares) = _writeStataPut(FACTORY_V14, CBETH, uint256(1e36) / 2200e18, 5000e6);
        vm.warp(expiry + 300);

        vm.startPrank(holder);
        vm.expectRevert();
        ex.flashExercise(otm, otmShares, _one(WETH_USDC), false, 0, block.timestamp);
        vm.expectRevert();
        ex.flashExercise(otm, otmShares, _one(WETH_USDC), true, 0, block.timestamp);
        vm.stopPrank();
        assertEq(IERC20(otm).balanceOf(holder), otmShares, "holder keeps OTM options");

        // Attacker with own grant cannot exercise holder's options.
        vm.prank(attacker);
        IGreekFactory(FACTORY_V14).addPermissions(address(ex), PERM_EXERCISE);
        vm.prank(attacker);
        vm.expectRevert();
        ex.flashExercise(itm, itmShares, _one(WETH_USDC), false, 0, block.timestamp);
        assertEq(IERC20(itm).balanceOf(holder), itmShares);

        // Hostile pool rewriting c.holder to `holder` is rejected.
        StataForkRewritingPool evil = new StataForkRewritingPool(WETH, USDC, holder);
        deal(WETH, address(evil), 10e18);
        vm.prank(attacker);
        vm.expectRevert(GreekFlashExerciseERC4626.Unauthorized.selector);
        ex.flashExercise(itm, itmShares, _one(address(evil)), false, 0, block.timestamp);
        assertEq(IERC20(itm).balanceOf(holder), itmShares);

        // Wrong route terminal asset (cbETH/WETH pool -> payToken = WETH != USDC) reverts with AssetMismatch.
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(GreekFlashExerciseERC4626.AssetMismatch.selector, USDC, WETH));
        ex.flashExercise(cbEthPut, cbShares, _one(CBETH_WETH), false, 0, block.timestamp);
    }

    // ---------------------------------------------------------------- helpers

    /// Deposit real USDC into real stataBasUSDC via ERC-4626 `deposit`, mint a put on `factoryAddr`,
    /// and transfer the longs to `holder`.
    function _writeStataPut(address factoryAddr, address underlying, uint256 strike, uint256 usdcDeposit)
        internal
        returns (address opt, uint256 shares)
    {
        deal(USDC, writer, usdcDeposit);
        vm.startPrank(writer);
        IERC20(USDC).approve(STATA_BAS_USDC, usdcDeposit);
        shares = IStataToken(STATA_BAS_USDC).deposit(usdcDeposit, writer);

        opt = _mintPutToHolder(factoryAddr, underlying, strike, shares);
        vm.stopPrank();
        assertEq(IERC20(opt).balanceOf(holder), shares);
    }

    /// Supply real USDC to Aave V3 Base to obtain real aBasUSDC, wrap it into stataBasUSDC via
    /// `deposit(amount, writer, 0, false)`, mint a put on `factoryAddr`, and transfer the longs to `holder`.
    function _writeStataPutFromAToken(address factoryAddr, address underlying, uint256 strike, uint256 usdcDeposit)
        internal
        returns (address opt, uint256 shares)
    {
        deal(USDC, writer, usdcDeposit);
        vm.startPrank(writer);
        IERC20(USDC).approve(AAVE_POOL, usdcDeposit);
        IAavePool(AAVE_POOL).supply(USDC, usdcDeposit, writer, 0);

        uint256 aBal = IERC20(A_BAS_USDC).balanceOf(writer);
        assertGt(aBal, 0, "received aBasUSDC");
        IERC20(A_BAS_USDC).approve(STATA_BAS_USDC, aBal);
        shares = IStataToken(STATA_BAS_USDC).deposit(aBal, writer, 0, false);

        opt = _mintPutToHolder(factoryAddr, underlying, strike, shares);
        vm.stopPrank();
        assertEq(IERC20(opt).balanceOf(holder), shares);
    }

    function _mintPutToHolder(address factoryAddr, address underlying, uint256 strike, uint256 shares)
        internal
        returns (address opt)
    {
        opt = IGreekFactory(factoryAddr)
            .createOption(IGreekFactory.CreateParams(STATA_BAS_USDC, underlying, expiry, strike, true, true, 3600));
        IERC20(STATA_BAS_USDC).approve(factoryAddr, shares);
        IGreekOption(opt).mint(shares);
        require(IERC20(opt).transfer(holder, shares));
    }

    function _one(address a) internal pure returns (address[] memory p) {
        p = new address[](1);
        p[0] = a;
    }

    function _two(address a, address b) internal pure returns (address[] memory p) {
        p = new address[](2);
        (p[0], p[1]) = (a, b);
    }

    function _assertClean(address factoryAddr, address opt, address underlying) internal view {
        address e = address(ex);
        assertEq(IERC20(USDC).balanceOf(e), 0, "usdc left");
        assertEq(IERC20(A_BAS_USDC).balanceOf(e), 0, "aBasUSDC left");
        assertEq(IERC20(STATA_BAS_USDC).balanceOf(e), 0, "stataBasUSDC left");
        assertEq(IERC20(WETH).balanceOf(e), 0, "weth left");
        assertEq(IERC20(underlying).balanceOf(e), 0, "underlying left");
        assertEq(IERC20(opt).balanceOf(e), 0, "options left");
        assertEq(IERC20(underlying).allowance(e, factoryAddr), 0, "factory allowance left");
    }
}

contract StataForkRewritingPool {
    address public immutable token0;
    address public immutable token1;
    address immutable victim;

    constructor(address t0, address t1, address v) {
        (token0, token1, victim) = (t0, t1, v);
    }

    function swap(address to, bool, int256, uint160, bytes calldata data) external returns (int256, int256) {
        GreekFlashExerciseERC4626.Ctx memory c = abi.decode(data, (GreekFlashExerciseERC4626.Ctx));
        c.holder = victim;
        require(IERC20(token0).transfer(to, c.strike));
        (int256 a0, int256 a1) = (-int256(c.strike), int256(1e6));
        GreekFlashExerciseERC4626(to).uniswapV3SwapCallback(a0, a1, abi.encode(c));
        return (a0, a1);
    }
}
