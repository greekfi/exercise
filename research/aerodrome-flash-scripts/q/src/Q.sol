// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IPool {
    function swap(address, bool, int256, uint160, bytes calldata) external returns (int256, int256);
}

/// Quote a v3-style pool by really calling swap and reverting out of the callback with the deltas.
/// A quote that comes back also proves the pool calls the callback name we implement.
contract Q {
    uint160 constant MIN = 4295128740;
    uint160 constant MAX = 1461446703485210103287273052203988822378723970341;

    function q(address pool, bool zeroForOne, int256 amt)
        external
        returns (uint8 status, int256 a0, int256 a1, bytes memory raw)
    {
        try IPool(pool).swap(address(this), zeroForOne, amt, zeroForOne ? MIN : MAX, "") {
            status = 3; // swap returned without calling back: should not happen
        } catch (bytes memory r) {
            if (r.length == 68 && bytes4(r) == 0xdeadbeef) {
                status = 1;
                assembly { a0 := mload(add(r, 36)) a1 := mload(add(r, 68)) }
            } else {
                status = 2; // reverted before or instead of our callback
                raw = r;
            }
        }
    }

    function _cb(int256 a0, int256 a1) internal pure {
        assembly {
            let p := mload(0x40)
            mstore(p, shl(224, 0xdeadbeef))
            mstore(add(p, 4), a0)
            mstore(add(p, 36), a1)
            revert(p, 68)
        }
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata) external pure { _cb(a0, a1); }
    function pancakeV3SwapCallback(int256 a0, int256 a1, bytes calldata) external pure { _cb(a0, a1); }
}
