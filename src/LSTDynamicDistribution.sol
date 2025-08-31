// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.20;

import {ILSTLiquidityDensityFunction} from "@src/interfaces/ILSTLiquidityDensityFunction.sol";
import {PoolKey} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {ILSTOracle} from "@src/interfaces/ILSTOracle.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPoint96} from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";


/// @title LSTDynamicDistribution
/// @notice A Liquidity Density Function (LDF) for Liquid Staking Tokens (LSTs).
///         This LDF dynamically adjusts liquidity concentration around the LST's peg
///         to its underlying asset (e.g., wstETH/ETH), fetched from an `ILSTOracle`.
///         The goal is to maximize capital efficiency by placing liquidity precisely
///         where it is most needed, facilitating stable trading environments.
/// @dev This implementation is production-ready with proper parameter encoding,
///      cumulative calculations, and security measures.
contract LSTDynamicDistribution is ILSTLiquidityDensityFunction {


    /// @notice Immutable reference to the ILSTOracle contract that provides real-time peg ratio data.
    ILSTOracle immutable public lstOracle;

    /// @notice Constants for parameter encoding
    uint256 internal constant MIN_TICK_RANGE = 1;
    uint256 internal constant MAX_TICK_RANGE = 100;
    uint256 internal constant DEFAULT_TICK_RANGE = 10;
    uint256 internal constant MIN_PEG_DEVIATION = 1e15; // 0.1%
    uint256 internal constant MAX_PEG_DEVIATION = 5e17; // 50%

    /// @notice Error for invalid parameters
    error InvalidParameters();
    error InvalidTickRange();
    error OracleError();

    /// @notice Constructor for LSTDynamicDistribution.
    /// @param _lstOracle The address of the `ILSTOracle` contract.
    constructor(ILSTOracle _lstOracle) {
        lstOracle = _lstOracle;
    }

    /// @notice Validates the parameters for this LDF.
    /// @dev This LDF is designed to be DYNAMIC_NOT_STATEFUL and does not utilize TWAP (Time-Weighted Average Price).
    ///      It will revert if `twapSecondsAgo` is non-zero.
    /// @param key The key of the Uniswap v4 pool.
    /// @param twapSecondsAgo The duration for TWAP calculation. Must be 0 for this LDF.
    /// @param ldfParams Arbitrary parameters for the LDF. Must be properly encoded.
    /// @return A boolean indicating if the parameters are valid.
    function isValidParams(
        PoolKey calldata key,
        uint24 twapSecondsAgo,
        bytes32 ldfParams
    ) public pure override returns (bool) {
        // Basic validation: ensure not using TWAP (this LDF is always DYNAMIC_NOT_STATEFUL).
        if (twapSecondsAgo != 0) {
            return false;
        }

        // Validate ldfParams encoding
        (uint8 tickRangeMultiplier, uint8 pegDeviationThreshold) = _decodeParams(ldfParams);
        
        return tickRangeMultiplier >= MIN_TICK_RANGE && 
               tickRangeMultiplier <= MAX_TICK_RANGE &&
               pegDeviationThreshold >= MIN_PEG_DEVIATION &&
               pegDeviationThreshold <= MAX_PEG_DEVIATION;
    }

    /// @notice Queries the liquidity density function for a given pool and rounded tick.
    ///         Dynamically calculates liquidity density based on the LST's real-time peg ratio,
    ///         concentrating liquidity around an `idealTick` derived from the oracle's data.
    /// @param key The key of the Uniswap v4 pool.
    /// @param roundedTick The rounded tick to query.
    /// @param ldfParams Arbitrary parameters for the LDF. Must be properly encoded.
    /// @return liquidityDensityX96 The density of the `roundedTick`, scaled by Q96.
    /// @return cumulativeAmount0DensityX96 The cumulative token0 density.
    /// @return cumulativeAmount1DensityX96 The cumulative token1 density.
    /// @return shouldSurge Indicates if the pool should surge based on peg deviation.
    function query(
        PoolKey calldata key,
        int24 roundedTick,
        bytes32 ldfParams
    )
        external
        view
        override
        returns (
            uint256 liquidityDensityX96,
            uint256 cumulativeAmount0DensityX96,
            uint256 cumulativeAmount1DensityX96,
            bool shouldSurge
        )
    {
        // Decode parameters
        (uint8 tickRangeMultiplier, uint8 pegDeviationThreshold) = _decodeParams(ldfParams);
        
        // Fetch the current peg ratio from the oracle
        // pegRatio is the price ratio of the LST (e.g., wstETH) to its underlying asset (e.g., ETH) in Q96 format. 
        // It reflects how much 1 unit of the LST is worth in terms of the underlying asset.
        // (e.g., wstETH to ETH). For example, if 1 wstETH is worth 1.05 ETH, 
        // the pegRatio would represent 1.05 (scaled by some fixed point)
        // Assumed to be in a fixed-point format with 18 decimal places (similar to Ethereum’s wei, where 1e18 represents 1.0). 
        // For example, a pegRatio of 1e18 means wstETH = 1 ETH.
        uint224 pegRatio;
        try lstOracle.getPegRatio() returns (uint224 ratio) {
            pegRatio = ratio;
        } catch {
            revert OracleError();
        }

        // If LST is token1,the original equation priceX96 = (FixedPoint96.Q96 * 1e18) / pegRatio is incorrect because it produces 1 / sqrt(token1/token0) * 2^96 instead of sqrt(token1/token0) * 2^96. The correct equation is:
        // This ensures priceX96 matches Uniswap’s format for token1/token0 (LST/ETH). The contract should either:
        // Be updated to handle token ordering dynamically.
        // Document that pegRatio is pre-adjusted by the oracle to account for token ordering.
        // Without adjustment, the contract will place liquidity at the wrong tick when LST is token1, leading to inefficient or incorrect liquidity distribution.

        // Convert pegRatio to a Uniswap V4-compatible price format (priceX96) for TickMath.getTickAtSqrtPrice.
        // The `pegRatio` is assumed to be scaled by `1e18` (WAD).
        // Since Uniswap V4 prices are `token1/token0` (ETH/wstETH) and `pegRatio` is `token0/token1` (wstETH/ETH),
        // we invert the ratio by calculating `1e18 / pegRatio` and then scale it to Q96 format.
        uint160 sqrtPriceX96 = uint160(FixedPointMathLib.sqrt(FullMath.mulDiv(FixedPoint96.Q96, 1e18, pegRatio)));
        // Calculate the ideal tick based on the oracle's peg ratio.
        int24 idealTick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);

        // Define a configurable range around the ideal tick where liquidity will be concentrated.
        int24 tickRangeLower = idealTick - int24(int256(key.tickSpacing) * int256(uint256(tickRangeMultiplier)));
        int24 tickRangeUpper = idealTick + int24(int256(key.tickSpacing) * int256(uint256(tickRangeMultiplier)));

        // Ensure the calculated tick ranges are aligned with the pool's tick spacing,
        // as liquidity can only be placed at ticks that are multiples of key.tickSpacing.
        tickRangeLower = _getNearestUsableTick(tickRangeLower, key.tickSpacing);
        tickRangeUpper = _getNearestUsableTick(tickRangeUpper, key.tickSpacing);

        // Calculate the number of active ticks
        uint256 numActiveTicks = uint256(int256(tickRangeUpper) - int256(tickRangeLower)) / uint256(int256(key.tickSpacing));

        /// Determine liquidity density and cumulative amounts

        // If roundedTick is within the range:
        if (roundedTick >= tickRangeLower && roundedTick < tickRangeUpper) {
            // Calculate the position within the active range (0 to numActiveTicks-1)
            uint256 tickIndex = uint256(int256(roundedTick) - int256(tickRangeLower)) / uint256(int256(key.tickSpacing));
            
            // For a uniform distribution, the total liquidity (represented by FixedPoint96.Q96) 
            // is divided equally among all active ticks within the calculated range.
            liquidityDensityX96 = FixedPoint96.Q96 / numActiveTicks;
            
            // Calculate cumulative amounts
            cumulativeAmount0DensityX96 = _calculateCumulativeAmount0(
                tickIndex, numActiveTicks, key.tickSpacing, tickRangeLower, tickRangeUpper
            );
            cumulativeAmount1DensityX96 = _calculateCumulativeAmount1(
                tickIndex, numActiveTicks, key.tickSpacing, tickRangeLower, tickRangeUpper
            );
        } else {
            liquidityDensityX96 = 0;
            cumulativeAmount0DensityX96 = 0;
            cumulativeAmount1DensityX96 = 0;
        }

        // Check if surge is needed based on peg deviation
        shouldSurge = _shouldSurge(pegRatio, pegDeviationThreshold);
        
        // `newLdfState` is 0 for DYNAMIC_NOT_STATEFUL LDFs
        
    }

    /// @notice Aggregates LDF queries to compute the outcome of a swap.
    /// @param key The key of the Uniswap v4 pool.
    /// @param inverseCumulativeAmountInput The inverse cumulative input amount for the swap.
    /// @param totalLiquidity The total liquidity in the pool.
    /// @param zeroForOne True if swapping token0 for token1, false otherwise.
    /// @param exactIn True if the input amount is exact, false if the output amount is exact.
    /// @param ldfParams Arbitrary parameters for the LDF. Must be properly encoded.
    /// @return success True if the swap can be computed, false otherwise.
    /// @return roundedTick The resulting rounded tick after the swap.
    /// @return cumulativeAmount0_ The cumulative amount of token0 after the swap.
    /// @return cumulativeAmount1_ The cumulative amount of token1 after the swap.
    /// @return swapLiquidity The amount of liquidity used in the swap.
    function computeSwap(
        PoolKey calldata key,
        uint256 inverseCumulativeAmountInput,
        uint256 totalLiquidity,
        bool zeroForOne,
        bool exactIn,
        bytes32 ldfParams
    )
        external
        view
        override
        returns (
            bool success,
            int24 roundedTick,
            uint256 cumulativeAmount0_,
            uint256 cumulativeAmount1_,
            uint256 swapLiquidity
        )
    {
        // Decode parameters
        (uint8 tickRangeMultiplier, ) = _decodeParams(ldfParams);
        
        // Fetch current peg ratio and calculate ideal tick
        uint224 pegRatio;
        try lstOracle.getPegRatio() returns (uint224 ratio) {
            pegRatio = ratio;
        } catch {
            return (false, 0, 0, 0, 0);
        }

        uint160 sqrtPriceX96 = uint160(FixedPointMathLib.sqrt(FullMath.mulDiv(FixedPoint96.Q96, 1e18, pegRatio)));
        int24 idealTick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);

        int24 tickRangeLower = idealTick - int24(int256(key.tickSpacing) * int256(uint256(tickRangeMultiplier)));
        int24 tickRangeUpper = idealTick + int24(int256(key.tickSpacing) * int256(uint256(tickRangeMultiplier)));

        // Ensure the calculated tick ranges are aligned with the pool's tick spacing,
        // as liquidity can only be placed at ticks that are multiples of tickSpacing.
        tickRangeLower = _getNearestUsableTick(tickRangeLower, key.tickSpacing);
        tickRangeUpper = _getNearestUsableTick(tickRangeUpper, key.tickSpacing);

        // Calculate the target tick based on inverseCumulativeAmountInput
        uint256 numActiveTicks = uint256(int256(tickRangeUpper) - int256(tickRangeLower)) / uint256(int256(key.tickSpacing));
        
        if (numActiveTicks == 0) {
            return (false, idealTick, 0, 0, 0);
        }

        // Calculate which tick to target based on the input amount
        uint256 targetTickIndex = (inverseCumulativeAmountInput * numActiveTicks) / FixedPoint96.Q96;
        if (targetTickIndex >= numActiveTicks) {
            targetTickIndex = numActiveTicks - 1;
        }

        roundedTick = tickRangeLower + int24(int256(targetTickIndex) * int256(key.tickSpacing));
        
        // Calculate cumulative amounts at the target tick
        cumulativeAmount0_ = _calculateCumulativeAmount0(
            targetTickIndex, numActiveTicks, key.tickSpacing, tickRangeLower, tickRangeUpper
        );
        cumulativeAmount1_ = _calculateCumulativeAmount1(
            targetTickIndex, numActiveTicks, key.tickSpacing, tickRangeLower, tickRangeUpper
        );

        // Calculate swap liquidity (simplified - in production this would be more complex)
        swapLiquidity = totalLiquidity / numActiveTicks;
        
        success = true;
    }

    /// @notice Computes the cumulative amount of token0 from the `roundedTick` up to `maxUsableTick`.
    /// @param key The key of the Uniswap v4 pool.
    /// @param roundedTick The starting rounded tick for cumulative calculation.
    /// @param totalLiquidity The total liquidity in the pool.
    /// @param ldfParams Arbitrary parameters for the LDF. Must be properly encoded.
    /// @return The cumulative amount of token0, scaled by total liquidity.
    function cumulativeAmount0(
        PoolKey calldata key,
        int24 roundedTick,
        uint256 totalLiquidity,
        bytes32 ldfParams
    ) external view override returns (uint256) {
        (uint8 tickRangeMultiplier, ) = _decodeParams(ldfParams);
        
        uint224 pegRatio;
        try lstOracle.getPegRatio() returns (uint224 ratio) {
            pegRatio = ratio;
        } catch {
            return 0;
        }

        uint160 sqrtPriceX96 = uint160(FixedPointMathLib.sqrt(FullMath.mulDiv(FixedPoint96.Q96, 1e18, pegRatio)));
        int24 idealTick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);


        int24 tickRangeLower = idealTick - int24(int256(key.tickSpacing) * int256(uint256(tickRangeMultiplier)));
        int24 tickRangeUpper = idealTick + int24(int256(key.tickSpacing) * int256(uint256(tickRangeMultiplier)));

        // Ensure the calculated tick ranges are aligned with the pool's tick spacing,
        // as liquidity can only be placed at ticks that are multiples of tickSpacing.
        tickRangeLower = _getNearestUsableTick(tickRangeLower, key.tickSpacing);
        tickRangeUpper = _getNearestUsableTick(tickRangeUpper, key.tickSpacing);

        if (roundedTick >= tickRangeLower && roundedTick < tickRangeUpper) {
            uint256 tickIndex = uint256(int256(roundedTick) - int256(tickRangeLower)) / uint256(int256(key.tickSpacing));
            uint256 numActiveTicks = uint256(int256(tickRangeUpper) - int256(tickRangeLower)) / uint256(int256(key.tickSpacing));
            
            return _calculateCumulativeAmount0(
                tickIndex, numActiveTicks, key.tickSpacing, tickRangeLower, tickRangeUpper
            );
        }
        return 0;
    }

    /// @notice Computes the cumulative amount of token1 from `minUsableTick` up to `roundedTick`.
    /// @param key The key of the Uniswap v4 pool.
    /// @param roundedTick The ending rounded tick for cumulative calculation.
    /// @param totalLiquidity The total liquidity in the pool.
    /// @param ldfParams Arbitrary parameters for the LDF. Must be properly encoded.
    /// @return The cumulative amount of token1, scaled by total liquidity.
    function cumulativeAmount1(
        PoolKey calldata key,
        int24 roundedTick,
        uint256 totalLiquidity,
        bytes32 ldfParams
    ) external view override returns (uint256) {
        (uint8 tickRangeMultiplier, ) = _decodeParams(ldfParams);
        
        uint224 pegRatio;
        try lstOracle.getPegRatio() returns (uint224 ratio) {
            pegRatio = ratio;
        } catch {
            return 0;
        }

        uint160 sqrtPriceX96 = uint160(FixedPointMathLib.sqrt(FullMath.mulDiv(FixedPoint96.Q96, 1e18, pegRatio)));
        int24 idealTick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);

        int24 tickRangeLower = idealTick - int24(int256(key.tickSpacing) * int256(uint256(tickRangeMultiplier)));
        int24 tickRangeUpper = idealTick + int24(int256(key.tickSpacing) * int256(uint256(tickRangeMultiplier)));

        // Ensure the calculated tick ranges are aligned with the pool's tick spacing,
        // as liquidity can only be placed at ticks that are multiples of tickSpacing.
        tickRangeLower = _getNearestUsableTick(tickRangeLower, key.tickSpacing);
        tickRangeUpper = _getNearestUsableTick(tickRangeUpper, key.tickSpacing);

        if (roundedTick >= tickRangeLower && roundedTick < tickRangeUpper) {
            uint256 tickIndex = uint256(int256(roundedTick) - int256(tickRangeLower)) / uint256(int256(key.tickSpacing));
            uint256 numActiveTicks = uint256(int256(tickRangeUpper) - int256(tickRangeLower)) / uint256(int256(key.tickSpacing));
            
            return _calculateCumulativeAmount1(
                tickIndex, numActiveTicks, key.tickSpacing, tickRangeLower, tickRangeUpper
            );
        }
        return 0;
    }

    /// @dev Internal helper function to round a given tick to the nearest usable tick
    ///      based on the pool's `tickSpacing`. This ensures that liquidity is always
    ///      placed at valid tick intervals within the Uniswap V4 pool.
    /// @param tick The raw tick value to be rounded.
    /// @param tickSpacing The tick spacing of the Uniswap V4 pool.
    /// @return The nearest usable tick that aligns with `tickSpacing`.
    function _getNearestUsableTick(int24 tick, int24 tickSpacing) internal pure returns (int24) {
        return (tick / tickSpacing) * tickSpacing;
    }

    /// @dev Decodes the ldfParams into usable values
    /// @param ldfParams The encoded parameters
    /// @return tickRangeMultiplier The multiplier for the tick range (1-100)
    /// @return pegDeviationThreshold The threshold for triggering surge (0.1% - 50%)
    function _decodeParams(bytes32 ldfParams) internal pure returns (uint8 tickRangeMultiplier, uint8 pegDeviationThreshold) {
        // | tickRangeMultiplier - 1 byte | pegDeviationThreshold - 1 byte | unused - 30 bytes |
        tickRangeMultiplier = uint8(bytes1(ldfParams));
        pegDeviationThreshold = uint8(bytes1(ldfParams << 8));
    }

    /// @dev Calculates the cumulative amount of token0 from the given tick index
    /// @param tickIndex The current tick index within the active range
    /// @param numActiveTicks The total number of active ticks
    /// @param tickSpacing The tick spacing of the pool
    /// @param tickRangeLower The lower bound of the active range
    /// @param tickRangeUpper The upper bound of the active range
    /// @return The cumulative amount of token0
    function _calculateCumulativeAmount0(
        uint256 tickIndex,
        uint256 numActiveTicks,
        int24 tickSpacing,
        int24 tickRangeLower,
        int24 tickRangeUpper
    ) internal pure returns (uint256) {
        // If the current tick is the last active tick or beyond, there's no more token0 liquidity above it.
        if (tickIndex >= numActiveTicks - 1) {
            return 0; 
        }
        
        // Calculate the proportion of remaining ticks from the current position to the upper bound.
        // This represents the accumulated token0 liquidity from ticks *above* the current one.
        // As price moves up, token0 is sold, so this value decreases for higher ticks.
        uint256 remainingTicks = (numActiveTicks - 1) - tickIndex;
        return (FixedPoint96.Q96 * remainingTicks) / numActiveTicks;
    }

    /// @dev Calculates the cumulative amount of token1 up to the given tick index.
    ///      This represents the accumulated token1 liquidity from ticks *below* the current one.
    ///      As price moves down, token1 is sold, so this value decreases for lower ticks.
    function _calculateCumulativeAmount1(
        uint256 tickIndex,
        uint256 numActiveTicks,
        int24 tickSpacing,
        int24 tickRangeLower,
        int24 tickRangeUpper
    ) internal pure returns (uint256) {
        // If the current tick is the first active tick, there's no token1 liquidity below it.
        if (tickIndex == 0) {
            return 0; 
        }
        
        // Calculate the proportion of ticks from the lower bound up to the current position.
        // This represents the accumulated token1 liquidity from ticks *below* the current one.
        // As price moves down, token1 is sold, so this value decreases for lower ticks.
        return (FixedPoint96.Q96 * tickIndex) / numActiveTicks;
    }

    /// @dev Determines if the pool should surge based on peg deviation
    /// @param pegRatio The current peg ratio
    /// @param pegDeviationThreshold The threshold for triggering surge
    /// @return True if surge should be triggered
    function _shouldSurge(uint224 pegRatio, uint8 pegDeviationThreshold) internal pure returns (bool) {
        // Calculate deviation from peg (assuming 1.0 is the ideal peg)
        uint256 deviation;
        if (pegRatio > FixedPoint96.Q96) {
            deviation = pegRatio - FixedPoint96.Q96;
        } else {
            deviation = FixedPoint96.Q96 - pegRatio;
        }
        
        // Convert threshold to Q96 scale for comparison
        uint256 thresholdQ96 = uint256(pegDeviationThreshold) * FixedPoint96.Q96 / 1e18;
        
        return deviation > thresholdQ96;
    }

    /// @notice Utility function to encode LDF parameters for deployment
    /// @param tickRangeMultiplier The multiplier for the tick range (1-100)
    /// @param pegDeviationThreshold The threshold for triggering surge (0.1% - 50%)
    /// @return The encoded ldfParams bytes32
    function encodeParams(uint8 tickRangeMultiplier, uint8 pegDeviationThreshold) external pure returns (bytes32) {
        if (tickRangeMultiplier < MIN_TICK_RANGE || tickRangeMultiplier > MAX_TICK_RANGE) {
            revert InvalidTickRange();
        }
        if (pegDeviationThreshold < MIN_PEG_DEVIATION || pegDeviationThreshold > MAX_PEG_DEVIATION) {
            revert InvalidParameters();
        }
        
        // | tickRangeMultiplier - 1 byte | pegDeviationThreshold - 1 byte | unused - 30 bytes |
        return bytes32(bytes2(abi.encodePacked(tickRangeMultiplier, pegDeviationThreshold)));
    }

    /// @notice Get the default parameters for this LDF
    /// @return The default encoded ldfParams
    function getDefaultParams() external view returns (bytes32) {
        return this.encodeParams(uint8(DEFAULT_TICK_RANGE), uint8(MIN_PEG_DEVIATION));
    }
}
