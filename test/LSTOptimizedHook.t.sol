// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {LSTOptimizedHook} from "@src/LSTOptimizedHook.sol";
import {LSTDynamicDistribution} from "@src/LSTDynamicDistribution.sol";
import {ILSTOracle} from "@src/interfaces/ILSTOracle.sol";
import {ILSTLiquidityDensityFunction} from "@src/interfaces/ILSTLiquidityDensityFunction.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {WETH} from "solady/tokens/WETH.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IERC20Minimal} from "@uniswap/v4-core/src/interfaces/external/IERC20Minimal.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPoint96} from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";
import {BalanceDelta, BalanceDeltaLibrary, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

contract MockLSTOracle is ILSTOracle {
    uint224 public pegRatio;

    function setPegRatio(uint224 _pegRatio) public {
        pegRatio = _pegRatio;
    }

    function getPegRatio() external view override returns (uint224) {
        return pegRatio;
    }
}

contract LSTOptimizedHookTest is Test, Deployers {

    using BalanceDeltaLibrary for BalanceDelta;
    using CurrencyLibrary for Currency;

    LSTOptimizedHook public lstOptimizedHook;
    MockLSTOracle public mockLSTOracle;
    MockERC20 public LST_TOKEN;
    MockERC20 public WETH_MOCK;
    MockERC20 public OTHER_TOKEN;

    function setUp() public {
        vm.warp(1e9); // init block timestamp to reasonable value

        // Deploy v4 core contracts and routers
        deployFreshManagerAndRouters();

        // Deploy two test tokens and approve routers
        deployMintAndApprove2Currencies();

        // Deploy mock LST oracle
        mockLSTOracle = new MockLSTOracle();
        mockLSTOracle.setPegRatio(uint224(FixedPoint96.Q96)); // Set initial peg ratio to 1:1

        // Deploy mock ERC20 tokens for LST and WETH
        LST_TOKEN = new MockERC20("Liquid Staking Token", "LST", 18);
        WETH_MOCK = new MockERC20("Wrapped Ether", "WETH", 18);
        OTHER_TOKEN = new MockERC20("Other Token", "OTHER", 18);

        // Deploy LSTDynamicDistribution first
        LSTDynamicDistribution lstDynamicDistribution = new LSTDynamicDistribution(mockLSTOracle);
        
        // Deploy hook with the permissions it actually implements
        uint160 flags = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG |
            Hooks.AFTER_INITIALIZE_FLAG |
            Hooks.BEFORE_ADD_LIQUIDITY_FLAG |
            Hooks.AFTER_ADD_LIQUIDITY_FLAG |
            Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG |
            Hooks.AFTER_REMOVE_LIQUIDITY_FLAG |
            Hooks.BEFORE_SWAP_FLAG |
            Hooks.AFTER_SWAP_FLAG |
            Hooks.BEFORE_DONATE_FLAG |
            Hooks.AFTER_DONATE_FLAG
        );
        address hookAddress = address(uint160(uint256(type(uint160).max) & clearAllHookPermissionsMask | flags));

        // Deploy the LSTOptimizedHook to the permissioned address using deployCodeTo
        deployCodeTo(
            "LSTOptimizedHook.sol",
            abi.encode(IPoolManager(manager), lstDynamicDistribution, mockLSTOracle, IERC20Minimal(address(WETH_MOCK)), address(this)),
            hookAddress
        );
        lstOptimizedHook = LSTOptimizedHook(hookAddress);
    }

    function test_deployment() public {
        assertEq(address(lstOptimizedHook.lstOracle()), address(mockLSTOracle));
        assertEq(address(lstOptimizedHook.WETH()), address(WETH_MOCK));
        assertNotEq(address(lstOptimizedHook.lstDynamicDistribution()), address(0));
    }

    function test_getHooks() public {
        Hooks.Permissions memory expectedPermissions = Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: true,
            beforeAddLiquidity: true,
            afterAddLiquidity: true,
            beforeRemoveLiquidity: true,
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
        Hooks.Permissions memory actualPermissions = lstOptimizedHook.getHookPermissions();

        assertEq(actualPermissions.beforeInitialize, expectedPermissions.beforeInitialize);
        assertEq(actualPermissions.afterInitialize, expectedPermissions.afterInitialize);
        assertEq(actualPermissions.beforeAddLiquidity, expectedPermissions.beforeAddLiquidity);
        assertEq(actualPermissions.afterAddLiquidity, expectedPermissions.afterAddLiquidity);
        assertEq(actualPermissions.beforeRemoveLiquidity, expectedPermissions.beforeRemoveLiquidity);
        assertEq(actualPermissions.afterRemoveLiquidity, expectedPermissions.afterRemoveLiquidity);
        assertEq(actualPermissions.beforeSwap, expectedPermissions.beforeSwap);
        assertEq(actualPermissions.afterSwap, expectedPermissions.afterSwap);
        assertEq(actualPermissions.beforeDonate, expectedPermissions.beforeDonate);
        assertEq(actualPermissions.afterDonate, expectedPermissions.afterDonate);
        assertEq(actualPermissions.beforeSwapReturnDelta, expectedPermissions.beforeSwapReturnDelta);
        assertEq(actualPermissions.afterSwapReturnDelta, expectedPermissions.afterSwapReturnDelta);
        assertEq(actualPermissions.afterAddLiquidityReturnDelta, expectedPermissions.afterAddLiquidityReturnDelta);
        assertEq(actualPermissions.afterRemoveLiquidityReturnDelta, expectedPermissions.afterRemoveLiquidityReturnDelta);
    }

    function test_beforeSwap_onlyLSTPoolsSupported() public {
        // Create a pool key for two arbitrary tokens (not LST/WETH)
        Currency currency0 = Currency.wrap(address(OTHER_TOKEN));
        Currency currency1 = Currency.wrap(address(LST_TOKEN));

        PoolKey memory key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(lstOptimizedHook))
        });

        SwapParams memory params = SwapParams({
            zeroForOne: true,
            amountSpecified: -100 ether,
            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
        });

        vm.prank(address(manager));
        vm.expectRevert(LSTOptimizedHook.LSTOptimizedHook__OnlyLSTPoolsSupported.selector);
        lstOptimizedHook.beforeSwap(address(this), key, params, "");
    }

    function test_beforeSwap_happyPath() public {
        vm.prank(address(manager));
        // Create a pool key for LST/WETH
        Currency currency0 = Currency.wrap(address(LST_TOKEN));
        Currency currency1 = Currency.wrap(address(WETH_MOCK));

        PoolKey memory key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(lstOptimizedHook))
        });

        SwapParams memory params = SwapParams({
            zeroForOne: true,
            amountSpecified: -100 ether,
            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
        });

        (bytes4 selector, , ) = lstOptimizedHook.beforeSwap(address(this), key, params, "");
        assertEq(selector, lstOptimizedHook.beforeSwap.selector);
    }

    function test_afterSwap_happyPath() public {
        vm.prank(address(manager));
        // Create a pool key for LST/WETH
        Currency currency0 = Currency.wrap(address(LST_TOKEN));
        Currency currency1 = Currency.wrap(address(WETH_MOCK));

        PoolKey memory key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(lstOptimizedHook))
        });

        SwapParams memory params = SwapParams({
            zeroForOne: true,
            amountSpecified: -100 ether,
            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
        });

        // Mock BalanceDelta
        BalanceDelta delta = toBalanceDelta(int128(100), int128(-100));

        (bytes4 selector, ) = lstOptimizedHook.afterSwap(address(this), key, params, delta, "");
        assertEq(selector, lstOptimizedHook.afterSwap.selector);
    }

    function test_rebalance_onlyRebalancer() public {
        // Create a pool key for LST/WETH
        Currency currency0 = Currency.wrap(address(LST_TOKEN));
        Currency currency1 = Currency.wrap(address(WETH_MOCK));

        PoolKey memory key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(lstOptimizedHook))
        });

        vm.prank(address(0x1234)); // Prank from a non-rebalancer address
        vm.expectRevert(LSTOptimizedHook.LSTOptimizedHook__UnauthorizedRebalancer.selector);
        lstOptimizedHook.rebalance(key);
    }

    function test_hookConstants() public {
        // Test that hook constants are set correctly - access as constant, not function
        // Note: We can't directly test the constant value in tests as it's a constant
        // but we can verify the hook flags are properly set

        // Test that the hook address is valid
        Hooks.Permissions memory permissions = lstOptimizedHook.getHookPermissions();
        assertTrue(permissions.afterSwap);
        assertTrue(permissions.beforeSwap);
        assertTrue(permissions.beforeInitialize);
        assertTrue(permissions.afterInitialize);
    }

    function test_calculateRebalanceLiquidity() public {
        // Create a pool key for LST/WETH
        Currency currency0 = Currency.wrap(address(LST_TOKEN));
        Currency currency1 = Currency.wrap(address(WETH_MOCK));

        PoolKey memory key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(lstOptimizedHook))
        });

        // Test different tick deviation scenarios
        int24 currentTick = 1000;
        int24 idealTick = 1200; // 200 tick deviation

        // Since the test contract is the rebalancer, we can call rebalance directly
        // This should trigger rebalancing logic but won't execute due to test environment
        lstOptimizedHook.rebalance(key);
    }

    function test_dynamicPegRatioChanges() public {
        // Test how the hook responds to peg ratio changes

        // Set a deviated peg ratio (1.1 instead of 1.0)
        uint224 deviatedPegRatio = uint224(FixedPoint96.Q96 * 11 / 10); // 1.1
        mockLSTOracle.setPegRatio(deviatedPegRatio);

        vm.prank(address(manager));

        // Create a pool key for LST/WETH
        Currency currency0 = Currency.wrap(address(LST_TOKEN));
        Currency currency1 = Currency.wrap(address(WETH_MOCK));

        PoolKey memory key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(lstOptimizedHook))
        });

        SwapParams memory params = SwapParams({
            zeroForOne: true,
            amountSpecified: -100 ether,
            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
        });

        BalanceDelta delta = toBalanceDelta(int128(100), int128(-100));

        // This should detect the peg deviation in afterSwap
        lstOptimizedHook.afterSwap(address(this), key, params, delta, "");

        // Reset to normal peg ratio
        mockLSTOracle.setPegRatio(uint224(FixedPoint96.Q96));
    }

    function test_rebalancingNeededEvent() public {
        // Test that RebalancingNeeded event is emitted when needed

        // Set a significantly deviated peg ratio that will definitely trigger rebalancing
        uint224 deviatedPegRatio = uint224(FixedPoint96.Q96 * 15 / 10); // 1.5 (50% deviation)
        mockLSTOracle.setPegRatio(deviatedPegRatio);

        // Create a pool key for LST/WETH
        Currency currency0 = Currency.wrap(address(LST_TOKEN));
        Currency currency1 = Currency.wrap(address(WETH_MOCK));

        PoolKey memory key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(lstOptimizedHook))
        });

        SwapParams memory params = SwapParams({
            zeroForOne: true,
            amountSpecified: -100 ether,
            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
        });

        BalanceDelta delta = toBalanceDelta(int128(100), int128(-100));

        // Expect RebalancingNeeded event to be emitted (check only poolId, not tick values)
        vm.prank(address(manager));
        vm.expectEmit(true, false, false, false);
        emit LSTOptimizedHook.RebalancingNeeded(key.toId(), 0, 0);

        lstOptimizedHook.afterSwap(address(this), key, params, delta, "");

        // Reset peg ratio
        mockLSTOracle.setPegRatio(uint224(FixedPoint96.Q96));
    }

    function test_LDFIntegration() public {
        // Test that the LDF is properly integrated
        ILSTLiquidityDensityFunction ldf = lstOptimizedHook.getLDF();

        assertNotEq(address(ldf), address(0));

        // Cast to LSTDynamicDistribution to access specific properties
        LSTDynamicDistribution lstLdf = LSTDynamicDistribution(address(ldf));
        assertEq(address(lstLdf.lstOracle()), address(mockLSTOracle));
    }

    function test_tickDeviationThresholds() public {
        // Test different tick deviation scenarios

        // Create a pool key for LST/WETH
        Currency currency0 = Currency.wrap(address(LST_TOKEN));
        Currency currency1 = Currency.wrap(address(WETH_MOCK));

        PoolKey memory key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(lstOptimizedHook))
        });

        SwapParams memory params = SwapParams({
            zeroForOne: true,
            amountSpecified: -100 ether,
            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
        });

        BalanceDelta delta = toBalanceDelta(int128(100), int128(-100));

        // Test with normal peg ratio (should not trigger rebalancing)
        mockLSTOracle.setPegRatio(uint224(FixedPoint96.Q96)); // 1.0
        vm.prank(address(manager));
        lstOptimizedHook.afterSwap(address(this), key, params, delta, "");

        // Test with slight deviation (should not trigger rebalancing)
        uint224 slightDeviation = uint224(FixedPoint96.Q96 * 101 / 100); // 1.01
        mockLSTOracle.setPegRatio(slightDeviation);
        vm.prank(address(manager));
        lstOptimizedHook.afterSwap(address(this), key, params, delta, "");

        // Test with significant deviation (should trigger rebalancing)
        uint224 significantDeviation = uint224(FixedPoint96.Q96 * 110 / 100); // 1.10
        mockLSTOracle.setPegRatio(significantDeviation);

        vm.prank(address(manager));
        vm.expectEmit(true, false, false, false); // Only check poolId, not tick values
        emit LSTOptimizedHook.RebalancingNeeded(key.toId(), 0, 0);

        lstOptimizedHook.afterSwap(address(this), key, params, delta, "");

        // Reset peg ratio
        mockLSTOracle.setPegRatio(uint224(FixedPoint96.Q96));
    }

    function test_setRebalancer() public {
        // Test that only the current rebalancer can set a new rebalancer
        address newRebalancer = address(0x5678);
        
        // Current rebalancer (test contract) should be able to set new rebalancer
        lstOptimizedHook.setRebalancer(newRebalancer);
        assertEq(lstOptimizedHook.rebalancer(), newRebalancer);
        
        // Non-rebalancer should not be able to set rebalancer
        vm.prank(address(0x1234));
        vm.expectRevert(LSTOptimizedHook.LSTOptimizedHook__UnauthorizedRebalancer.selector);
        lstOptimizedHook.setRebalancer(address(0x9999));
        
        // Cannot set rebalancer to zero address
        vm.prank(newRebalancer);
        vm.expectRevert(LSTOptimizedHook.LSTOptimizedHook__UnauthorizedRebalancer.selector);
        lstOptimizedHook.setRebalancer(address(0));
        
        // Reset rebalancer back to test contract for other tests
        vm.prank(newRebalancer);
        lstOptimizedHook.setRebalancer(address(this));
    }
}
