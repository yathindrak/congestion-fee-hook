pragma solidity ^0.8.26;

import {BaseDynamicFee} from "@openzeppelin/uniswap-hooks/fee/BaseDynamicFee.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/*
 * CongestionFeeHook
 *
 * Dynamically adjusts the LP fee based on network congestion using block.basefee.
 * - The fee is expressed in ppm (parts-per-million), where 10_000 ppm = 1%.
 * - When basefee is below a lower threshold, the fee stays at minFeePpm.
 * - When basefee is above an upper threshold, the fee stays at maxFeePpm.
 * - Between thresholds, the fee is linearly interpolated.
 *
 * This aims to charge more during busy periods and less when the network is quiet.
 */
contract CongestionFeeHook is BaseDynamicFee, Ownable2Step {
    error InvalidFee();
    error FeeOrder();
    error FeeOutOfRange();
    error LowerZero();
    error BadThresholds();

    // Fee bounds in ppm (1e-6). Examples: 500 = 0.05%, 3000 = 0.30%
    uint24 public minFeePpm;
    uint24 public maxFeePpm;

    // Basefee thresholds in wei used for interpolation
    uint256 public lowerBasefeeWei;
    uint256 public upperBasefeeWei;

    // Last computed fee for off-chain inspection and testing
    uint24 public lastComputedFeePpm;

    event ParametersUpdated(uint24 minFeePpm, uint24 maxFeePpm, uint256 lowerBasefeeWei, uint256 upperBasefeeWei);

    constructor(
        IPoolManager _poolManager,
        address _hookManager,
        uint24 _minFeePpm,
        uint24 _maxFeePpm,
        uint256 _lowerBasefeeWei,
        uint256 _upperBasefeeWei
    ) BaseDynamicFee(_poolManager) Ownable(_hookManager) {
        _setFeeBounds(_minFeePpm, _maxFeePpm);
        _setBasefeeThresholds(_lowerBasefeeWei, _upperBasefeeWei);
    }

    function getHookPermissions()
        public
        pure
        override
        returns (Hooks.Permissions memory)
    {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterAddLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function _beforeSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata,
        bytes calldata
    ) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        uint24 feePpm = _getFee(key);
        lastComputedFeePpm = feePpm;
        // Tell the PoolManager to use this dynamically computed fee for this swap
        uint24 feeWithFlag = feePpm | LPFeeLibrary.OVERRIDE_FEE_FLAG;
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, feeWithFlag);
    }

    // Core fee logic scales with block.basefee between minFeePpm and maxFeePpm
    function _getFee(PoolKey calldata) internal view override returns (uint24) {
        // If basefee is zero (some L2s), default to min fee
        uint256 bf = block.basefee;
        if (bf == 0 || bf <= lowerBasefeeWei) return minFeePpm;
        if (bf >= upperBasefeeWei) return maxFeePpm;

        uint256 feeSpan = uint256(maxFeePpm) - uint256(minFeePpm);
        uint256 basefeeSpan = upperBasefeeWei - lowerBasefeeWei; // > 0 by construction
        uint256 bfOffset = bf - lowerBasefeeWei;

        // Linear interpolation between min and max based on basefee position
        // within [lowerBasefeeWei, upperBasefeeWei].
        uint256 interpolated = uint256(minFeePpm) + (feeSpan * bfOffset) / basefeeSpan;
        if (interpolated > type(uint24).max) {
            return maxFeePpm;
        }
        return uint24(interpolated);
    }

    function setFeeBounds(uint24 _minFeePpm, uint24 _maxFeePpm) external onlyOwner {
        _setFeeBounds(_minFeePpm, _maxFeePpm);
        emit ParametersUpdated(minFeePpm, maxFeePpm, lowerBasefeeWei, upperBasefeeWei);
    }

    function setBasefeeThresholds(uint256 _lowerBasefeeWei, uint256 _upperBasefeeWei) external onlyOwner {
        _setBasefeeThresholds(_lowerBasefeeWei, _upperBasefeeWei);
        emit ParametersUpdated(minFeePpm, maxFeePpm, lowerBasefeeWei, upperBasefeeWei);
    }

    function _setFeeBounds(uint24 _minFeePpm, uint24 _maxFeePpm) internal {
        if (_minFeePpm == 0 || _maxFeePpm == 0) revert InvalidFee();
        if (_minFeePpm > _maxFeePpm) revert FeeOrder();
        if (_maxFeePpm > 1_000_000) revert FeeOutOfRange();
        minFeePpm = _minFeePpm;
        maxFeePpm = _maxFeePpm;
    }

    function _setBasefeeThresholds(uint256 _lowerBasefeeWei, uint256 _upperBasefeeWei) internal {
        if (_lowerBasefeeWei == 0) revert LowerZero();
        if (_upperBasefeeWei <= _lowerBasefeeWei) revert BadThresholds();
        lowerBasefeeWei = _lowerBasefeeWei;
        upperBasefeeWei = _upperBasefeeWei;
    }
}


