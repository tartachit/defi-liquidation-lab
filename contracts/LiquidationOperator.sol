//SPDX-License-Identifier: Unlicense
pragma solidity ^0.8.7;

import "hardhat/console.sol";

// ----------------------INTERFACE------------------------------

// Aave
// https://docs.aave.com/developers/the-core-protocol/lendingpool/ilendingpool

interface ILendingPool {
    /**
     * Function to liquidate a non-healthy position collateral-wise, with Health Factor below 1
     * - The caller (liquidator) covers `debtToCover` amount of debt of the user getting liquidated, and receives
     *   a proportionally amount of the `collateralAsset` plus a bonus to cover market risk
     * @param collateralAsset The address of the underlying asset used as collateral, to receive as result of theliquidation
     * @param debtAsset The address of the underlying borrowed asset to be repaid with the liquidation
     * @param user The address of the borrower getting liquidated
     * @param debtToCover The debt amount of borrowed `asset` the liquidator wants to cover
     * @param receiveAToken `true` if the liquidators wants to receive the collateral aTokens, `false` if he wants
     * to receive the underlying collateral asset directly
     **/
    function liquidationCall(
        address collateralAsset,
        address debtAsset,
        address user,
        uint256 debtToCover,
        bool receiveAToken
    ) external;

    /**
     * Returns the user account data across all the reserves
     * @param user The address of the user
     * @return totalCollateralETH the total collateral in ETH of the user
     * @return totalDebtETH the total debt in ETH of the user
     * @return availableBorrowsETH the borrowing power left of the user
     * @return currentLiquidationThreshold the liquidation threshold of the user
     * @return ltv the loan to value of the user
     * @return healthFactor the current health factor of the user
     **/
    function getUserAccountData(address user)
        external
        view
        returns (
            uint256 totalCollateralETH,
            uint256 totalDebtETH,
            uint256 availableBorrowsETH,
            uint256 currentLiquidationThreshold,
            uint256 ltv,
            uint256 healthFactor
        );
}

// UniswapV2

// https://github.com/Uniswap/v2-core/blob/master/contracts/interfaces/IERC20.sol
// https://docs.uniswap.org/protocol/V2/reference/smart-contracts/Pair-ERC-20
interface IERC20 {
    // Returns the account balance of another account with address _owner.
    function balanceOf(address owner) external view returns (uint256);

    /**
     * Allows _spender to withdraw from your account multiple times, up to the _value amount.
     * If this function is called again it overwrites the current allowance with _value.
     * Lets msg.sender set their allowance for a spender.
     **/
    function approve(address spender, uint256 value) external; // return type is deleted to be compatible with USDT

    /**
     * Transfers _value amount of tokens to address _to, and MUST fire the Transfer event.
     * The function SHOULD throw if the message caller’s account balance does not have enough tokens to spend.
     * Lets msg.sender send pool tokens to an address.
     **/
    function transfer(address to, uint256 value) external returns (bool);
}

// https://github.com/Uniswap/v2-periphery/blob/master/contracts/interfaces/IWETH.sol
interface IWETH is IERC20 {
    // Convert the wrapped token back to Ether.
    function withdraw(uint256) external;
}

// https://github.com/Uniswap/v2-core/blob/master/contracts/interfaces/IUniswapV2Callee.sol
// The flash loan liquidator we plan to implement this time should be a UniswapV2 Callee
interface IUniswapV2Callee {
    function uniswapV2Call(
        address sender,
        uint256 amount0,
        uint256 amount1,
        bytes calldata data
    ) external;
}

// https://github.com/Uniswap/v2-core/blob/master/contracts/interfaces/IUniswapV2Factory.sol
// https://docs.uniswap.org/protocol/V2/reference/smart-contracts/factory
interface IUniswapV2Factory {
    // Returns the address of the pair for tokenA and tokenB, if it has been created, else address(0).
    function getPair(address tokenA, address tokenB)
        external
        view
        returns (address pair);
}

// https://github.com/Uniswap/v2-core/blob/master/contracts/interfaces/IUniswapV2Pair.sol
// https://docs.uniswap.org/protocol/V2/reference/smart-contracts/pair
interface IUniswapV2Pair {
    /**
     * Swaps tokens. For regular swaps, data.length must be 0.
     * Also see [Flash Swaps](https://docs.uniswap.org/contracts/v2/concepts/core-concepts/flash-swaps).
     **/
    function swap(
        uint256 amount0Out,
        uint256 amount1Out,
        address to,
        bytes calldata data
    ) external;

    /**
     * Returns the reserves of token0 and token1 used to price trades and distribute liquidity.
     * See Pricing[https://docs.uniswap.org/contracts/V2/concepts/advanced-topics/pricing].
     * Also returns the block.timestamp (mod 2**32) of the last block during which an interaction occured for the pair.
     **/
    function getReserves()
        external
        view
        returns (
            uint112 reserve0,
            uint112 reserve1,
            uint32 blockTimestampLast
        );
}

// ----------------------IMPLEMENTATION------------------------------

contract LiquidationOperator is IUniswapV2Callee {
    uint8 public constant health_factor_decimals = 18;

    // สินทรัพย์และ Pool ที่เกี่ยวข้อง
    IERC20 constant WBTC = IERC20(0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599);
    IWETH constant WETH = IWETH(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);
    IERC20 constant USDT = IERC20(0xdAC17F958D2ee523a2206206994597C13D831ec7);

    IUniswapV2Factory constant uniswapV2Factory = IUniswapV2Factory(0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f);
    IUniswapV2Pair immutable uniswapV2Pair_WETH_USDT; // Pool สำหรับ Flash Loan และ Repay
    IUniswapV2Pair immutable uniswapV2Pair_WBTC_WETH; // Pool สำหรับแลก WBTC เป็น WETH

    ILendingPool constant lendingPool = ILendingPool(0x7d2768dE32b0b80b7a3454c06BdAc94A69DDc7A9);

    address constant liquidationTarget = 0x59CE4a2AC5bC3f5F225439B2993b86B42f6d3e9F;
    
    // *** สำหรับการรันแต่ละกรณี ***
    // 2,000 USDT = 2000 * 10^6
    // 5,000 USDT = 5000 * 10^6
    // 10,000 USDT = 10000 * 10^6
    uint256 public constant debt_to_cover = 10000 * 10**6; 

    constructor() {
        uniswapV2Pair_WETH_USDT = IUniswapV2Pair(uniswapV2Factory.getPair(address(WETH), address(USDT)));
        uniswapV2Pair_WBTC_WETH = IUniswapV2Pair(uniswapV2Factory.getPair(address(WBTC), address(WETH)));
    }

    receive() external payable {}

    // ฟังก์ชันช่วยคำนวณ (คงเดิม)
    function getAmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) internal pure returns (uint256 amountOut) {
        uint256 amountInWithFee = amountIn * 997;
        uint256 numerator = amountInWithFee * reserveOut;
        uint256 denominator = reserveIn * 1000 + amountInWithFee;
        amountOut = numerator / denominator;
    }

    function getAmountIn(uint256 amountOut, uint256 reserveIn, uint256 reserveOut) internal pure returns (uint256 amountIn) {
        uint256 numerator = reserveIn * amountOut * 1000;
        uint256 denominator = (reserveOut - amountOut) * 997;
        amountIn = (numerator / denominator) + 1;
    }

    function operate() external {
        // 1. ตรวจสอบ Health Factor (ตามโจทย์)
        (,,,,, uint256 healthFactor) = lendingPool.getUserAccountData(liquidationTarget);
        require(healthFactor < (10 ** health_factor_decimals), "Health factor > 1");

        // 2. เริ่มต้น Flash Swap: ขอกู้ USDT ออกมาเพื่อไปจ่ายหนี้
        // เรากู้ USDT จาก Pool WETH/USDT
        uniswapV2Pair_WETH_USDT.swap(0, debt_to_cover, address(this), "$");

        // 3. หลังจากจบ Loop ใน uniswapV2Call แล้ว ให้แลก WETH ที่เหลือเป็น ETH ส่งกลับให้ผู้รัน
        uint256 remainingWETH = WETH.balanceOf(address(this));
        if (remainingWETH > 0) {
            WETH.withdraw(remainingWETH);
            payable(msg.sender).transfer(address(this).balance);
        }
    }

    function uniswapV2Call(address, uint256, uint256 amount1, bytes calldata) external override {
        assert(msg.sender == address(uniswapV2Pair_WETH_USDT));
        
        // ดึงค่า Reserve ของ Pool ต่างๆ
        (uint256 rETH1, uint256 rUSDT1, ) = uniswapV2Pair_WETH_USDT.getReserves();
        (uint256 rWBTC2, uint256 rETH2, ) = uniswapV2Pair_WBTC_WETH.getReserves();

        // ขั้นตอนที่ 1: นำ USDT ที่ได้จาก Flash Swap ไป Liquidate
        uint256 amountUSDTReceived = amount1;
        USDT.approve(address(lendingPool), amountUSDTReceived);
        
        // Liquidate เป้าหมาย -> จะได้ WBTC กลับมาเข้า Contract นี้
        lendingPool.liquidationCall(address(WBTC), address(USDT), liquidationTarget, amountUSDTReceived, false);
        uint256 collateralWBTC = WBTC.balanceOf(address(this));

        // ขั้นตอนที่ 2: นำ WBTC ไปแลกเป็น WETH (เพื่อให้มีเงินไปคืน Flash Swap และเหลือกำไรเป็น ETH)
        WBTC.transfer(address(uniswapV2Pair_WBTC_WETH), collateralWBTC);
        uint256 amountOutWETH = getAmountOut(collateralWBTC, rWBTC2, rETH2);
        uniswapV2Pair_WBTC_WETH.swap(0, amountOutWETH, address(this), "");

        // ขั้นตอนที่ 3: คำนวณหาจำนวน WETH ที่ต้องคืนให้ Uniswap (Repay)
        // เนื่องจากเรากู้ USDT มา เราต้องคืนเป็น WETH (เพราะเป็น Flash Swap)
        uint256 repayWETHAmount = getAmountIn(amountUSDTReceived, rETH1, rUSDT1);
        
        // ตรวจสอบว่า WETH ที่ได้มาจากการขาย WBTC พอคืนหนี้หรือไม่ (ถ้าไม่พอจะ Revert อัตโนมัติ)
        WETH.transfer(address(uniswapV2Pair_WETH_USDT), repayWETHAmount);
    }
}