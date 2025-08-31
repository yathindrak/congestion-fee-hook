// SPDX-License-Identifier: MIT
// not used?
pragma solidity ^0.8.19;

import {FixedPoint96} from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";

library FullMathX96 {
    /// @notice Divides a `uint256` value `x` by another `uint256` value `y`,
    ///         and returns the result with Q96 fixed-point precision.
    ///         Effectively calculates `(x * 2^96) / y`.
    /// @param x The numerator.
    /// @param y The denominator.
    /// @return The result of the division in Q96 format.
    /// @dev Reverts if `y` is zero to prevent division by zero errors.
    function div(uint256 x, uint256 y) internal pure returns (uint256) {
        if (y == 0) revert("FullMathX96: DIVISION_BY_ZERO");
        return (x * FixedPoint96.Q96) / y;
    }
}
