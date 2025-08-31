// SPDX-License-Identifier: BUSL-1.1

pragma solidity ^0.8.19;

import "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

import {FixedPoint96} from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";

library RebalanceLogic {

    using FixedPointMathLib for *;

    /// @dev Creates a rebalance order for LST pools.
    /// This is a simplified version focused on LST-specific rebalancing logic.
    function rebalance(
        Currency inputToken,
        Currency outputToken,
        uint256 inputAmount,
        uint256 outputAmount,
        uint256 rebalanceThreshold
    ) external pure returns (bool shouldRebalance) {
        // Simple rebalancing logic for LST pools
        // Rebalance if the input amount exceeds the threshold
        shouldRebalance = inputAmount >= rebalanceThreshold;
    }

    /// @dev Computes rebalance parameters for LST pools
    function computeRebalanceParams(
        uint256 currentBalance0,
        uint256 currentBalance1,
        uint256 targetRatio0,
        uint256 targetRatio1,
        uint256 rebalanceThreshold
    ) external pure returns (
        bool shouldRebalance,
        uint256 inputAmount,
        uint256 outputAmount
    ) {
        // Calculate current ratio
        uint256 currentRatio = currentBalance0 > 0 ? 
            (currentBalance0 * FixedPoint96.Q96) / currentBalance1 : 0;
        
        // Calculate target ratio
        uint256 targetRatio = targetRatio0 > 0 ? 
            (targetRatio0 * FixedPoint96.Q96) / targetRatio1 : 0;
        
        // Check if rebalancing is needed
        uint256 ratioDifference = currentRatio > targetRatio ? 
            currentRatio - targetRatio : targetRatio - currentRatio;
        
        shouldRebalance = ratioDifference > rebalanceThreshold;
        
        if (shouldRebalance) {
            // Simple rebalancing calculation
            if (currentRatio > targetRatio) {
                // Too much of token0, need to swap token0 for token1
                inputAmount = (currentBalance0 * ratioDifference) / FixedPoint96.Q96;
                outputAmount = (inputAmount * targetRatio) / FixedPoint96.Q96;
            } else {
                // Too much of token1, need to swap token1 for token0
                inputAmount = (currentBalance1 * ratioDifference) / FixedPoint96.Q96;
                outputAmount = (inputAmount * FixedPoint96.Q96) / targetRatio;
            }
        }
    }

    /// @dev Gets the current tick from a price
    function getTickFromPrice(uint160 sqrtPriceX96) external pure returns (int24 tick) {
        tick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);
    }

    /// @dev Gets the price from a tick
    function getPriceFromTick(int24 tick) external pure returns (uint160 sqrtPriceX96) {
        sqrtPriceX96 = TickMath.getSqrtPriceAtTick(tick);
    }
}
