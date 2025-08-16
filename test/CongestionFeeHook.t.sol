pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {Vm} from "forge-std/Vm.sol";

import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

import {CongestionFeeHook} from "../src/CongestionFeeHook.sol";

contract CongestionFeeHookTest is Test, Deployers {
    using CurrencyLibrary for Currency;

    CongestionFeeHook hook;

    function setUp() public {
        // Deploy v4 core contracts and routers
        deployFreshManagerAndRouters();

        // Deploy two test tokens and approve routers
        deployMintAndApprove2Currencies();

        // Deploy hook with BEFORE_SWAP and AFTER_INITIALIZE permissions at a permissioned address
        uint160 flags = uint160(Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_INITIALIZE_FLAG);
        address hookAddress = address(uint160(uint256(type(uint160).max) & clearAllHookPermissionsMask | flags));

        // Deploy directly to the permissioned address with constructor args so storage is initialized
        deployCodeTo(
            "CongestionFeeHook.sol",
            abi.encode(IPoolManager(manager), address(this), uint24(500), uint24(3000), uint256(10 gwei), uint256(100 gwei)),
            hookAddress
        );
        hook = CongestionFeeHook(hookAddress);
        console2.log("Hook deployed at permissioned address:", hookAddress);

        // Initialize a pool with dynamic fee sentinel
        (key,) = initPool(currency0, currency1, hook, LPFeeLibrary.DYNAMIC_FEE_FLAG, SQRT_PRICE_1_1);
        console2.log("Pool initialized with dynamic fee flag");

        // Add initial liquidity to ensure swaps can occur
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: -120, tickUpper: 120, liquidityDelta: 1e18, salt: 0}),
            ZERO_BYTES
        );
        console2.log("Seeded initial liquidity");
    }

    function test_fee_bounds_validation() public {
        // min > max should revert
        vm.expectRevert(CongestionFeeHook.FeeOrder.selector);
        hook.setFeeBounds(4000, 3000);

        // max > 1_000_000 should revert
        vm.expectRevert(CongestionFeeHook.FeeOutOfRange.selector);
        hook.setFeeBounds(1, 1_000_001);

        // zero fee should revert
        vm.expectRevert(CongestionFeeHook.InvalidFee.selector);
        hook.setFeeBounds(0, 100);
    }

    function test_basefee_thresholds_validation() public {
        vm.expectRevert(CongestionFeeHook.LowerZero.selector);
        hook.setBasefeeThresholds(0, 10 gwei);

        vm.expectRevert(CongestionFeeHook.BadThresholds.selector);
        hook.setBasefeeThresholds(20 gwei, 10 gwei);
    }

    function test_interpolation_low_basefee_uses_min() public {
        // Set a low basefee; expect min fee
        vm.fee(1 gwei);

        // Trigger beforeSwap via a tiny swap to fetch fee
        PoolSwapTest.TestSettings memory testSettings = PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: true, amountSpecified: -100, sqrtPriceLimitX96: SQRT_PRICE_1_2}),
            testSettings,
            ZERO_BYTES
        );
        console2.log("Computed fee (low basefee):", hook.lastComputedFeePpm());
        assertEq(hook.lastComputedFeePpm(), 500);
    }

    function test_interpolation_high_basefee_uses_max() public {
        vm.fee(200 gwei);

        PoolSwapTest.TestSettings memory testSettings = PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: true, amountSpecified: -100, sqrtPriceLimitX96: SQRT_PRICE_1_2}),
            testSettings,
            ZERO_BYTES
        );
        console2.log("Computed fee (high basefee):", hook.lastComputedFeePpm());
        assertEq(hook.lastComputedFeePpm(), 3000);
    }

    function test_interpolation_mid_basefee_between_bounds() public {
        // Mid-point between 10 gwei and 100 gwei is 55 gwei → expect roughly mid fee
        vm.fee(55 gwei);

        PoolSwapTest.TestSettings memory testSettings = PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: true, amountSpecified: -100, sqrtPriceLimitX96: SQRT_PRICE_1_2}),
            testSettings,
            ZERO_BYTES
        );

        // Linear interpolation between 500 and 3000 at midpoint → 1750
        console2.log("Computed fee (mid basefee):", hook.lastComputedFeePpm());
        assertEq(hook.lastComputedFeePpm(), 1750);
    }
}


 