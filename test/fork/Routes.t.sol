// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

interface IPool {
    function factory() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function liquidity() external view returns (uint128);
}

/// Every route in routes/base.json against Base, at the latest block: each pool comes from the route's
/// factory, trades exactly tokens[i] and tokens[i + 1], has liquidity, and the route ends in USDC.
/// Depth is not checked here (it moves; research/aerodrome-flash-scripts measures it).
/// Skips itself when ALCHEMY_API_KEY is unset.
contract RoutesForkTest is Test {
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

    function setUp() public {
        if (bytes(vm.envOr("ALCHEMY_API_KEY", string(""))).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork("base");
    }

    function test_fork_everyRouteIsWellFormed() public view {
        string memory json = vm.readFile("routes/base.json");
        assertEq(vm.parseJsonUint(json, ".chain_id"), 8453);
        address factory = vm.parseJsonAddress(json, ".factory");
        uint256 n;
        for (; vm.keyExistsJson(json, string.concat(".routes[", vm.toString(n), "]")); ++n) {
            string memory k = string.concat(".routes[", vm.toString(n), "]");
            string memory sym = vm.parseJsonString(json, string.concat(k, ".symbol"));
            address[] memory pools = vm.parseJsonAddressArray(json, string.concat(k, ".pools"));
            address[] memory tokens = vm.parseJsonAddressArray(json, string.concat(k, ".tokens"));
            assertTrue(pools.length == 1 || pools.length == 2, sym);
            assertEq(tokens.length, pools.length + 1, sym);
            assertEq(tokens[0], vm.parseJsonAddress(json, string.concat(k, ".underlying")), sym);
            assertEq(tokens[tokens.length - 1], USDC, sym);
            for (uint256 i; i < pools.length; ++i) {
                IPool p = IPool(pools[i]);
                assertEq(p.factory(), factory, sym);
                (address a, address b) = (p.token0(), p.token1());
                assertTrue((a == tokens[i] && b == tokens[i + 1]) || (a == tokens[i + 1] && b == tokens[i]), sym);
                assertGt(p.liquidity(), 0, sym);
            }
        }
        assertEq(n, 33, "routes");
    }
}
