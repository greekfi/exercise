// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IV3PoolQ {
    function token0() external view returns (address);
    function swap(address, bool, int256, uint160, bytes calldata) external returns (int256, int256);
}

/// @title  V3Quoter
/// @notice Never deployed. Quotes a v3-style pool (Aerodrome Slipstream, Uniswap v3) by calling its real
///         `swap` and reverting out of the callback with the deltas. Use `quoteExact` for each hop of a
///         GreekFlashExerciseV3 route, which requires full fills. Used through eth_call with a state override
///         (hedger/flash_exercise.py embeds this runtime code) and by the fork tests.
contract V3Quoter {
    error PartialFill();

    uint160 private constant MIN = 4295128740;
    uint160 private constant MAX = 1461446703485210103287273052203988822378723970341;

    /// @param spec > 0 requests selling `spec` of `tokenIn`; < 0 requests buying `-spec` of the other token
    /// @return paid what the pool would pay out; owed what it would be owed, including partial fills
    function quote(address pool, address tokenIn, int256 spec) public returns (uint256 paid, uint256 owed) {
        bool zeroForOne = tokenIn == IV3PoolQ(pool).token0();
        try IV3PoolQ(pool).swap(address(this), zeroForOne, spec, zeroForOne ? MIN : MAX, "") {
            revert("no callback");
        } catch (bytes memory r) {
            if (r.length != 64) {
                assembly {
                    revert(add(r, 32), mload(r))
                }
            }
            (int256 a0, int256 a1) = abi.decode(r, (int256, int256));
            (paid, owed) = zeroForOne ? (uint256(-a1), uint256(a0)) : (uint256(-a0), uint256(a1));
        }
    }

    /// @notice Quote a full fill, reverting with PartialFill if the requested input or output cannot fill.
    /// @param spec > 0 sells exactly `spec` of `tokenIn`; < 0 buys exactly `-spec` of the other token
    /// @return paid what the pool would pay out; owed what it would be owed
    function quoteExact(address pool, address tokenIn, int256 spec) external returns (uint256 paid, uint256 owed) {
        (paid, owed) = quote(pool, tokenIn, spec);
        if (spec > 0 ? owed != uint256(spec) : paid != uint256(-spec)) revert PartialFill();
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata) external pure {
        bytes memory r = abi.encode(a0, a1);
        assembly {
            revert(add(r, 32), 64)
        }
    }
}
