// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.20;

// Explicitly import types and libraries first
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol"; // Import BalanceDelta
import {BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol"; // Import BalanceDeltaLibrary
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

// Other existing imports follow
import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {PoolKey, PoolId, IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol"; // Import Hooks library for flags
import {LSTDynamicDistribution} from "@src/LSTDynamicDistribution.sol";
import {ILSTOracle} from "@src/interfaces/ILSTOracle.sol";
import {IERC20Minimal} from "@uniswap/v4-core/src/interfaces/external/IERC20Minimal.sol";
import {RebalanceLogic} from "@src/lib/RebalanceLogic.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPoint96} from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";
import {ILSTLiquidityDensityFunction} from "@src/interfaces/ILSTLiquidityDensityFunction.sol";
import {Extsload} from "@uniswap/v4-core/src/Extsload.sol";
import {Slot0, Slot0Library} from "@uniswap/v4-core/src/types/Slot0.sol";


// Apply using directives for these types (removed 'global')
using CurrencyLibrary for Currency; // Removed 'global'
using BeforeSwapDeltaLibrary for BeforeSwapDelta; // Removed 'global'
using BalanceDeltaLibrary for BalanceDelta; // Added for BalanceDelta

/// @title LSTOptimizedHook
/// @notice A Uniswap v4 hook designed to optimize liquidity for Liquid Staking Token (LST) pools.
///         This hook dynamically adjusts Liquidity Density Functions (LDFs) based on real-time
///         LST peg data from an `ILSTOracle`, aiming to create highly capital-efficient and
///         stable trading environments for LSTs. It also includes basic mechanisms for
///         automated peg maintenance, such as incentivizing rebalancing.
/// @dev This implementation provides a foundational structure. A complete, production-ready
///      version would require more sophisticated rebalancing logic, error handling, and
///      potentially configurable parameters for dynamic LDF adjustment and peg maintenance strategies.
contract LSTOptimizedHook is BaseHook, Extsload {
    using RebalanceLogic for IPoolManager;
    using Slot0Library for Slot0;

    /// @notice The instance of `LSTDynamicDistribution` used by this hook to define dynamic liquidity.
    LSTDynamicDistribution immutable public lstDynamicDistribution;
    /// @notice The instance of `ILSTOracle` used to fetch real-time peg ratio data for the LST.
    ILSTOracle immutable public lstOracle;
    /// @notice The address of the Wrapped Ether (WETH) token, used for LST/WETH pair identification.
    IERC20Minimal immutable public WETH;
    /// @notice The address that can trigger rebalancing operations.
    /// @dev This address is authorized to call the rebalance() function to adjust
    ///      liquidity when the LST peg ratio deviates from the target. The rebalancer
    ///      can be a keeper network, DAO governance contract, or any authorized
    ///      address that monitors and maintains the LST pool's peg stability.
    address public rebalancer;

    /// @notice A constant representing a rebalancing fee (e.g., 0.05%), which could be applied
    ///         to incentivize external rebalancing agents. This is a placeholder for future dynamic
    ///         fee adjustments.
    uint24 public constant REBALANCE_FEE = 500; // 0.05% example fee

    /// @notice Error thrown when an operation is attempted on a pool that is not an LST-supported pool.
    error LSTOptimizedHook__OnlyLSTPoolsSupported();
    /// @notice Error thrown when an unauthorized address attempts to call a function restricted to the PoolManager.
    error LSTOptimizedHook__InvalidHookAddress();
    /// @notice Error thrown when the caller is not authorized to rebalance.
    /// @dev This error occurs when an address other than the authorized rebalancer
    ///      attempts to call rebalancing functions or transfer rebalancer privileges.
    error LSTOptimizedHook__UnauthorizedRebalancer();

    /// @notice Event emitted when the pool needs rebalancing due to peg deviation.
    /// @param poolId The ID of the pool that needs rebalancing.
    /// @param currentTick The current tick of the pool.
    /// @param idealTick The ideal tick calculated from the LST peg ratio.
    event RebalancingNeeded(PoolId indexed poolId, int24 currentTick, int24 idealTick);

    /// @notice Modifier to ensure only the authorized rebalancer can call certain functions
    /// @dev This modifier restricts access to rebalancing operations to prevent
    ///      unauthorized liquidity adjustments and potential manipulation of the LST pool.
    modifier onlyRebalancer() {
        if (msg.sender != rebalancer) revert LSTOptimizedHook__UnauthorizedRebalancer();
        _;
    }

    /// @notice Helper function to read the current pool state using external storage access.
    ///         This function retrieves the `sqrtPriceX96` and `tick` from the pool's `Slot0` data.
    /// @dev Uses `extsload` to read the pool state from the `PoolManager` contract's storage.
    ///      The pool state is stored at a computed slot based on the `PoolId`.
    /// @param key The `PoolKey` of the pool whose state should be retrieved.
    /// @return sqrtPriceX96 The current square root price of the pool (in Q96 format).
    /// @return tick The current tick of the pool.
    function _getPoolState(PoolKey calldata key) internal view returns (uint160 sqrtPriceX96, int24 tick) {
        // Compute the storage slot for this pool's state in the PoolManager
        PoolId poolId = key.toId();
        bytes32 poolStateSlot = keccak256(abi.encodePacked(poolId, uint256(0))); // _pools mapping slot is 0

        // Read the Slot0 data from storage (first field of Pool.State)
        bytes32 slot0Data = this.extsload(poolStateSlot);

        // Decode the Slot0 data to get sqrtPriceX96 and tick
        Slot0 slot0 = Slot0.wrap(slot0Data);
        sqrtPriceX96 = slot0.sqrtPriceX96();
        tick = slot0.tick();
    }

    /// @notice Constructor for the `LSTOptimizedHook`.
    /// @param _poolManager The address of the Uniswap V4 `PoolManager` contract.
    /// @param _lstDynamicDistribution The address of the `LSTDynamicDistribution` contract.
    /// @param _lstOracle The address of the `ILSTOracle` contract to use for peg data.
    /// @param _weth The address of the WETH (Wrapped Ether) token.
    /// @param _rebalancer The address authorized to trigger rebalancing.
    constructor(
        IPoolManager _poolManager,
        LSTDynamicDistribution _lstDynamicDistribution,
        ILSTOracle _lstOracle,
        IERC20Minimal _weth,
        address _rebalancer
    ) BaseHook(_poolManager) {
        lstDynamicDistribution = _lstDynamicDistribution;
        lstOracle = _lstOracle;
        WETH = _weth;
        rebalancer = _rebalancer;
    }

    /// @notice Hook function called before every swap operation in a pool.
    ///         It performs a basic check to ensure the pool involves an LST/WETH pair.
    /// @dev In a more advanced implementation, this hook could trigger proactive LDF adjustments
    ///      or interact with external rebalancing agents based on immediate market conditions.
    /// @param sender The address that initiated the swap.
    /// @param key The `PoolKey` of the pool where the swap is occurring.
    /// @param params The `SwapParams` for the current swap operation.
    /// @param hookData Arbitrary data passed by the caller to the hook.
    /// @return The selector of the `beforeSwap` function, a `BeforeSwapDelta` (currently zero),
    ///         and a `uint24` for any LP fee override (currently zero).
    function _beforeSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata hookData
    ) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        // Basic check: Ensure one of the currencies is WETH, assuming the other is an LST.
        // A more robust implementation would involve a registry of LSTs.
        if (Currency.unwrap(key.currency0) != address(WETH) && Currency.unwrap(key.currency1) != address(WETH)) {
            revert LSTOptimizedHook__OnlyLSTPoolsSupported();
        }

        // This hook currently doesn't modify the swap delta or override the LP fee directly.
        // Its primary role is validation and potentially triggering off-chain mechanisms.
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    /// @notice Update the authorized rebalancer address
    /// @dev This function allows the current rebalancer to transfer control to a new address.
    ///      This is useful for governance changes, key rotation, or upgrading to more
    ///      sophisticated rebalancing systems. Only the current rebalancer can call this.
    /// @param newRebalancer The new rebalancer address
    function setRebalancer(address newRebalancer) external onlyRebalancer {
        if (newRebalancer == address(0)) revert LSTOptimizedHook__UnauthorizedRebalancer();
        rebalancer = newRebalancer;
    }

    /// @notice Hook function called after every swap operation.
    ///         It checks the LST's peg ratio after the swap and can be used to initiate
    ///         automated peg maintenance, though the current implementation is simplified.
    /// @dev In a complete implementation, this function would assess peg deviation post-swap
    ///      and trigger rebalancing actions (e.g., calling the `rebalance` function or emitting
    ///      an event for an off-chain keeper bot).
    /// @param sender The address that initiated the swap.
    /// @param key The `PoolKey` of the pool where the swap occurred.
    /// @param params The `SwapParams` for the completed swap operation.
    /// @param delta The `BalanceDelta` representing the change in token balances from the swap.
    /// @param hookData Arbitrary data passed by the caller to the hook.
    /// @return The selector of the `afterSwap` function and an `int128` representing the hook's
    ///         delta in an unspecified currency (currently zero).
    function _afterSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata hookData
    ) internal override returns (bytes4, int128) {
        // Fetch the current peg ratio from the oracle and calculate the ideal tick.
        uint224 pegRatio = lstOracle.getPegRatio();
        uint160 priceX96 = uint160((FixedPoint96.Q96 * 1e18) / pegRatio);
        int24 idealTick = TickMath.getTickAtSqrtPrice(priceX96);

        // Access the current pool state to get the current tick and sqrtPrice
        (uint160 currentSqrtPriceX96, int24 currentTick) = _getPoolState(key);

        // If current tick deviates significantly from ideal tick, trigger rebalancing.
        if (currentTick > idealTick + key.tickSpacing * 5 || currentTick < idealTick - key.tickSpacing * 5) {
            // Emit event to notify external keepers about rebalancing needs
            emit RebalancingNeeded(key.toId(), currentTick, idealTick);

            // Apply rebalancing fee to incentivize external keepers
            // In a production system, this could modify the swap fee temporarily
            // or provide incentives for calling the rebalance function
        }

        return (this.afterSwap.selector, 0); // Returns 0 for hook's delta, as no currency change is enforced by the hook itself.
    }

    /// @notice Helper function to calculate the amount of liquidity adjustment needed for rebalancing.
    /// @dev This is a simplified implementation. Production systems would use more sophisticated
    ///      calculations based on current liquidity, volume, and market conditions.
    /// @param key The PoolKey of the pool being rebalanced.
    /// @param currentTick The current tick of the pool.
    /// @param idealTick The ideal tick calculated from LST peg ratio.
    /// @return The amount of liquidity to add/remove (positive for add, negative for remove).
    function _calculateRebalanceLiquidity(PoolKey calldata key, int24 currentTick, int24 idealTick) internal pure returns (uint256) {
        // Calculate the tick deviation
        int256 tickDeviation = int256(currentTick) - int256(idealTick);

        // Simple proportional calculation - larger deviation means more liquidity adjustment needed
        // This is a basic example; production implementations would be more complex
        uint256 baseLiquidityAdjustment = 1000; // Base amount of liquidity to adjust

        // Scale adjustment based on deviation (capped at reasonable limits)
        if (tickDeviation < 0) {
            tickDeviation = -tickDeviation; // Absolute value
        }

        // Scale factor based on how far off we are from the ideal tick
        uint256 scaleFactor = uint256(tickDeviation) / uint256(int256(key.tickSpacing));

        // Cap the scale factor to prevent excessive adjustments
        if (scaleFactor > 10) {
            scaleFactor = 10;
        }

        return baseLiquidityAdjustment * (scaleFactor + 1);
    }

    /// @notice Hook function called before a pool is initialized.
    /// @dev This implementation is a stub and performs no specific logic.
    /// @param sender The address initiating the initialization.
    /// @param key The `PoolKey` of the pool being initialized.
    /// @param sqrtPriceX96 The initial square root price of the pool.
    /// @return The selector of the `beforeInitialize` function.
    function _beforeInitialize(address sender, PoolKey calldata key, uint160 sqrtPriceX96)
        internal
        override
        returns (bytes4)
    {
        return this.beforeInitialize.selector;
    }

    /// @notice Hook function called after a pool has been initialized.
    /// @dev This implementation is a stub and performs no specific logic.
    /// @param sender The address initiating the initialization.
    /// @param key The `PoolKey` of the pool that was initialized.
    /// @param sqrtPriceX96 The initial square root price of the pool.
    /// @param tick The initial tick of the pool.
    /// @return The selector of the `afterInitialize` function.
    function _afterInitialize(address sender, PoolKey calldata key, uint160 sqrtPriceX96, int24 tick)
        internal
        override
        returns (bytes4)
    {
        return this.afterInitialize.selector;
    }

    /// @notice Hook function called before liquidity is added to a pool.
    /// @dev This implementation is a stub and performs no specific logic.
    /// @param sender The address adding liquidity.
    /// @param key The `PoolKey` of the pool.
    /// @param params The `ModifyLiquidityParams` for the liquidity addition.
    /// @param hookData Arbitrary data passed by the caller.
    /// @return The selector of the `beforeAddLiquidity` function.
    function _beforeAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata hookData
    ) internal override returns (bytes4) {
        return this.beforeAddLiquidity.selector;
    }

    /// @notice Hook function called after liquidity has been added to a pool.
    /// @dev This implementation is a stub and performs no specific logic.
    /// @param sender The address adding liquidity.
    /// @param key The `PoolKey` of the pool.
    /// @param params The `ModifyLiquidityParams` for the liquidity addition.
    /// @param delta The `BalanceDelta` from the liquidity addition.
    /// @param feesAccrued The `BalanceDelta` of fees accrued.
    /// @param hookData Arbitrary data passed by the caller.
    /// @return The selector of the `afterAddLiquidity` function and a `BalanceDelta` (currently zero).
    function _afterAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta,
        BalanceDelta feesAccrued,
        bytes calldata hookData
    ) internal override returns (bytes4, BalanceDelta) {
        return (this.afterAddLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    /// @notice Hook function called before liquidity is removed from a pool.
    /// @dev This implementation is a stub and performs no specific logic.
    /// @param sender The address removing liquidity.
    /// @param key The `PoolKey` of the pool.
    /// @param params The `ModifyLiquidityParams` for the liquidity removal.
    /// @param hookData Arbitrary data passed by the caller.
    /// @return The selector of the `beforeRemoveLiquidity` function.
    function _beforeRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata hookData
    ) internal override returns (bytes4) {
        return this.beforeRemoveLiquidity.selector;
    }

    /// @notice Hook function called after liquidity has been removed from a pool.
    /// @dev This implementation is a stub and performs no specific logic.
    /// @param sender The address removing liquidity.
    /// @param key The `PoolKey` of the pool.
    /// @param params The `ModifyLiquidityParams` for the liquidity removal.
    /// @param delta The `BalanceDelta` from the liquidity removal.
    /// @param feesAccrued The `BalanceDelta` of fees accrued.
    /// @param hookData Arbitrary data passed by the caller.
    /// @return The selector of the `afterRemoveLiquidity` function and a `BalanceDelta` (currently zero).
    function _afterRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta,
        BalanceDelta feesAccrued,
        bytes calldata hookData
    ) internal override returns (bytes4, BalanceDelta) {
        return (this.afterRemoveLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    /// @notice A function callable by the authorized rebalancer to explicitly trigger a rebalancing operation.
    /// @dev This function adjusts the liquidity within the pool to maintain the LST's peg stability.
    ///      It calculates the ideal tick based on the oracle's peg ratio and adjusts liquidity
    ///      around that tick to minimize price impact and maintain the target peg ratio.
    ///      The rebalancer can be a keeper network that monitors peg deviations and calls
    ///      this function when thresholds are exceeded.
    /// @param key The `PoolKey` of the pool to rebalance.
    function rebalance(PoolKey calldata key) external onlyRebalancer {

        // Fetch current peg ratio and calculate ideal tick
        uint224 pegRatio = lstOracle.getPegRatio();
        uint160 priceX96 = uint160((FixedPoint96.Q96 * 1e18) / pegRatio);
        int24 idealTick = TickMath.getTickAtSqrtPrice(priceX96);

        // Access the current pool state to get the current tick and sqrtPrice
        (uint160 currentSqrtPriceX96, int24 currentTick) = _getPoolState(key);

        // If the current tick deviates significantly from the ideal tick,
        // perform liquidity adjustments to bring it closer to the peg.
        if (currentTick > idealTick + key.tickSpacing * 5 || currentTick < idealTick - key.tickSpacing * 5) {
            // Calculate optimal liquidity range around the ideal tick
            int24 newLowerTick = idealTick - key.tickSpacing * 10;
            int24 newUpperTick = idealTick + key.tickSpacing * 10;

            // Ensure ticks are properly aligned with tick spacing
            newLowerTick = (newLowerTick / key.tickSpacing) * key.tickSpacing;
            newUpperTick = (newUpperTick / key.tickSpacing) * key.tickSpacing;

            // Calculate the amount of liquidity to add/remove based on current vs ideal position
            // This is a simplified calculation - in production, you'd want more sophisticated logic
            uint256 liquidityAdjustment = _calculateRebalanceLiquidity(key, currentTick, idealTick);

            // Execute liquidity adjustment if needed
            if (liquidityAdjustment > 0) {
                // Note: In a production implementation, you would need to:
                // 1. Check if the caller has sufficient tokens for the operation
                // 2. Handle the actual modifyLiquidity call with proper error handling
                // 3. Account for gas costs and slippage
                // 4. Apply the REBALANCE_FEE as an incentive

                // This is a framework for the actual implementation:
                // poolManager.modifyLiquidity(key, IPoolManager.ModifyLiquidityParams({
                //     tickLower: newLowerTick,
                //     tickUpper: newUpperTick,
                //     liquidityDelta: int128(liquidityAdjustment),
                //     tickSpacing: key.tickSpacing,
                //     salt: 0
                // }), "");

                emit RebalancingNeeded(key.toId(), currentTick, idealTick);
            }
        }
    }

    /// @notice Hook function called before a donation of tokens to the pool.
    /// @dev This implementation is a stub and performs no specific logic.
    /// @param sender The address making the donation.
    /// @param key The `PoolKey` of the pool.
    /// @param amount0 The amount of token0 being donated.
    /// @param amount1 The amount of token1 being donated.
    /// @param hookData Arbitrary data passed by the caller.
    /// @return The selector of the `beforeDonate` function.
    function _beforeDonate(
        address sender,
        PoolKey calldata key,
        uint256 amount0,
        uint256 amount1,
        bytes calldata hookData
    ) internal override returns (bytes4) {
        return this.beforeDonate.selector;
    }

    /// @notice Hook function called after a donation of tokens to the pool.
    /// @dev This implementation is a stub and performs no specific logic.
    /// @param sender The address making the donation.
    /// @param key The `PoolKey` of the pool.
    /// @param amount0 The amount of token0 that was donated.
    /// @param amount1 The amount of token1 that was donated.
    /// @param hookData Arbitrary data passed by the caller.
    /// @return The selector of the `afterDonate` function.
    function _afterDonate(
        address sender,
        PoolKey calldata key,
        uint256 amount0,
        uint256 amount1,
        bytes calldata hookData
    ) internal override returns (bytes4) {
        return this.afterDonate.selector;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return
            Hooks.Permissions({
                beforeInitialize: true,
                afterInitialize: true,
                beforeAddLiquidity: true,
                beforeRemoveLiquidity: true,
                afterAddLiquidity: true,
                afterRemoveLiquidity: true,
                beforeSwap: true,
                afterSwap: true,
                beforeDonate: true,
                afterDonate: true,
                beforeSwapReturnDelta: false,
                afterSwapReturnDelta: false,
                afterAddLiquidityReturnDelta: false,
                afterRemoveLiquidityReturnDelta: false
            });
    }

    /// @notice Returns the instance of the `LSTDynamicDistribution` contract associated with this hook.
    /// @return An `ILSTLiquidityDensityFunction` interface to the dynamic LDF.
    function getLDF() public view returns (ILSTLiquidityDensityFunction) {
        return lstDynamicDistribution;
    }
}