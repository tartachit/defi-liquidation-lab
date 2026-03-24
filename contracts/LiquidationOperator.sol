//SPDX-License-Identifier: Unlicense
pragma solidity ^0.8.7;

import "hardhat/console.sol";

// ----------------------INTERFACE------------------------------

interface ILendingPool {
    function liquidationCall(
        address collateralAsset,
        address debtAsset,
        address user,
        uint256 debtToCover,
        bool receiveAToken
    ) external;

    function getUserAccountData(
        address user
    )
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

interface IERC20 {
    function balanceOf(address owner) external view returns (uint256);
    function approve(address spender, uint256 value) external;
    function transfer(address to, uint256 value) external returns (bool);
}

interface IWETH is IERC20 {
    function withdraw(uint256) external;
}

interface IUniswapV2Callee {
    function uniswapV2Call(
        address sender,
        uint256 amount0,
        uint256 amount1,
        bytes calldata data
    ) external;
}

interface IUniswapV2Factory {
    function getPair(
        address tokenA,
        address tokenB
    ) external view returns (address pair);
}

interface IUniswapV2Pair {
    function swap(
        uint256 amount0Out,
        uint256 amount1Out,
        address to,
        bytes calldata data
    ) external;

    function getReserves()
        external
        view
        returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
}

// ----------------------IMPLEMENTATION------------------------------

contract LiquidationOperator is IUniswapV2Callee {
    uint8 public constant health_factor_decimals = 18;

    IERC20 constant USDC = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
    IWETH constant WETH = IWETH(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);

    IUniswapV2Factory constant uniswapV2Factory =
        IUniswapV2Factory(0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f);
    
    IUniswapV2Pair immutable uniswapV2Pair_WETH_USDC; 

    ILendingPool constant lendingPool =
        ILendingPool(0x7d2768dE32b0b80b7a3454c06BdAc94A69DDc7A9);

    address constant liquidationTarget = 0x63f6037d3e9d51ad865056BF7792029803b6eEfD;
    
    uint256 debt_USDC;

    function getAmountIn(
        uint256 amountOut,
        uint256 reserveIn,
        uint256 reserveOut
    ) internal pure returns (uint256 amountIn) {
        require(amountOut > 0, "UniswapV2Library: INSUFFICIENT_OUTPUT_AMOUNT");
        require(
            reserveIn > 0 && reserveOut > 0,
            "UniswapV2Library: INSUFFICIENT_LIQUIDITY"
        );
        uint256 numerator = reserveIn * amountOut * 1000;
        uint256 denominator = (reserveOut - amountOut) * 997;
        amountIn = (numerator / denominator) + 1;
    }

    constructor() {
        uniswapV2Pair_WETH_USDC = IUniswapV2Pair(
            uniswapV2Factory.getPair(address(WETH), address(USDC))
        );
        
        // หนี้ที่ต้องการ Liquidate = 8,128.956343 USDC
        debt_USDC = 8128956343; 
    }

    receive() external payable {}

    function operate() external {
        // 1. ตรวจสอบ Health Factor
        (, , , , , uint256 healthFactor) = lendingPool.getUserAccountData(liquidationTarget);
        require(healthFactor < (10 ** health_factor_decimals), "Not liquidatable");

        // 2. Flash Swap ยืม USDC (USDC เป็น token0 เพราะ Address น้อยกว่า WETH)
        uniswapV2Pair_WETH_USDC.swap(
            debt_USDC, 
            0, 
            address(this), 
            abi.encode("flashloan")
        );

        // 3. แปลงกำไร WETH เป็น ETH แล้วโอนเข้ากระเป๋าเรา
        uint256 profitWETH = WETH.balanceOf(address(this));
        if (profitWETH > 0) {
            WETH.withdraw(profitWETH);
            (bool success, ) = msg.sender.call{value: address(this).balance}("");
            require(success, "Transfer failed");
        }
    }

    // ฟังก์ชันนี้จะถูกเรียกอัตโนมัติโดย Uniswap V2 Pair ตอนที่เราทำ Flash Swap
    function uniswapV2Call(
        address sender,
        uint256 amount0,
        uint256 amount1,
        bytes calldata data
    ) external override {
        require(msg.sender == address(uniswapV2Pair_WETH_USDC), "Only Pair");

        // 2.1 ทำการ Liquidate โดยจ่าย USDC และรับ WETH ของเหยื่อมา
        uint256 debtToCover = amount0; // เรายืม USDC มาเป็น amount0
        USDC.approve(address(lendingPool), debtToCover);

        lendingPool.liquidationCall(
            address(WETH), // หลักประกันที่ยึดมาได้
            address(USDC), // หนี้ที่จ่ายแทน
            liquidationTarget,
            debtToCover,
            false 
        );

        // 2.2 คืนเงิน Flash Swap
        // ดึงค่า Reserve ปัจจุบันมาคำนวณว่าต้องจ่าย WETH เท่าไหร่
        // token0 = USDC, token1 = WETH
        (uint256 resUSDC, uint256 resWETH, ) = uniswapV2Pair_WETH_USDC.getReserves();
        
        uint256 repay_WETH = getAmountIn(debtToCover, resWETH, resUSDC);

        require(WETH.balanceOf(address(this)) >= repay_WETH, "Not enough profit to repay");
        
        // โอน WETH คืนกลับไปให้ Uniswap Pool
        WETH.transfer(address(uniswapV2Pair_WETH_USDC), repay_WETH);
    }
}