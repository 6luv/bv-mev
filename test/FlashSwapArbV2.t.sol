// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

// Foundry Test
import "forge-std/Test.sol";
import "forge-std/console.sol";

// FlashSwap 컨트랙트
import "../src/FlashSwapArbV2.sol";

// Mock 토큰
import "../src/mocks/TokenA.sol";
import "../src/mocks/TokenB.sol";

/// ------------------------------------------------------
/// 0.8.20 버전용 Uniswap V2 모사 컨트랙트들
/// ------------------------------------------------------

contract MockV2Pair is IUniswapV2Pair {
    address public override token0;
    address public override token1;

    uint112 private _reserve0;
    uint112 private _reserve1;

    constructor(address _token0, address _token1) {
        token0 = _token0;
        token1 = _token1;
    }

    function setReserves(uint112 r0, uint112 r1) external {
        _reserve0 = r0;
        _reserve1 = r1;
    }

    function getReserves()
        external
        view
        override
        returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast)
    {
        reserve0 = _reserve0;
        reserve1 = _reserve1;
        blockTimestampLast = 0;
    }

    function swap(
        uint amount0Out,
        uint amount1Out,
        address to,
        bytes calldata data
    ) external override {
        require(amount0Out > 0 || amount1Out > 0, "no output");

        if (amount0Out > 0) {
            IERC20(token0).transfer(to, amount0Out);
        }
        if (amount1Out > 0) {
            IERC20(token1).transfer(to, amount1Out);
        }

        // 플래시 스왑 콜백
        if (data.length > 0) {
            IUniswapV2Callee(to).uniswapV2Call(msg.sender, amount0Out, amount1Out, data);
        }
    }
}

contract MockV2Factory is IUniswapV2Factory {
    mapping(address => mapping(address => address)) public override getPair;

    function createPair(address tokenA, address tokenB) external returns (address pair) {
        require(tokenA != tokenB, "IDENTICAL_ADDRESSES");
        (address token0, address token1) = tokenA < tokenB
            ? (tokenA, tokenB)
            : (tokenB, tokenA);

        require(getPair[token0][token1] == address(0), "PAIR_EXISTS");

        MockV2Pair p = new MockV2Pair(token0, token1);
        pair = address(p);

        getPair[token0][token1] = pair;
        getPair[token1][token0] = pair;
    }
}

/// ------------------------------------------------------
/// FlashSwap + 2 풀 아비트라지 테스트
/// ------------------------------------------------------

contract FlashSwapArbV2Test is Test {
    MockV2Factory factory;
    MockV2Pair pairA; // A 풀: flash loan 하는 풀
    MockV2Pair pairB; // B 풀: 가격 다르게 세팅하는 풀

    TokenA tokenA;
    TokenB tokenB;

    FlashSwapArbV2 arb;

    address owner = address(this);

    function setUp() public {
        console.log("============================================");
        console.log(unicode"🧪 Uniswap V2 테스트 환경 설정 시작");

        // 1. factory, tokens 배포
        factory = new MockV2Factory();

        tokenA = new TokenA();
        tokenB = new TokenB();

        // TokenA / TokenB 는 constructor 에서 이미 1_000_000 ether 를 this 에 민트함
        console.log(unicode"TokenA 총 공급:", tokenA.totalSupply());
        console.log(unicode"TokenB 총 공급:", tokenB.totalSupply());
        console.log(unicode"테스트 컨트랙트 TokenA 잔고:", tokenA.balanceOf(address(this)));
        console.log(unicode"테스트 컨트랙트 TokenB 잔고:", tokenB.balanceOf(address(this)));

        // 2. A 풀 (flash loan용) 생성: factory 통해 생성
        address pairAAddr = factory.createPair(address(tokenA), address(tokenB));
        pairA = MockV2Pair(pairAAddr);

        // 3. B 풀 (다른 가격 풀) 생성: 별도 인스턴스
        pairB = new MockV2Pair(address(tokenA), address(tokenB));

        // 🔥 A 풀: 50,000 A : 5,000 B
        {
            uint112 rA0 = 50_000 ether; // token0 = A
            uint112 rA1 = 5_000 ether;  // token1 = B

            tokenA.transfer(address(pairA), rA0);
            tokenB.transfer(address(pairA), rA1);

            pairA.setReserves(rA0, rA1);

            console.log("--------------------------------------------");
            console.log(unicode"A 풀 초기 유동성 설정");
            console.log(unicode"A 풀 주소:", address(pairA));
            console.log(unicode"A 풀 reserve0(A):", rA0);
            console.log(unicode"A 풀 reserve1(B):", rA1);
        }

        // 🔥 B 풀: 5,000 A : 50,000 B
        {
            uint112 rB0 = 5_000 ether;  // token0 = A
            uint112 rB1 = 50_000 ether; // token1 = B

            tokenA.transfer(address(pairB), rB0);
            tokenB.transfer(address(pairB), rB1);

            pairB.setReserves(rB0, rB1);

            console.log("--------------------------------------------");
            console.log(unicode"B 풀 초기 유동성 설정");
            console.log(unicode"B 풀 주소:", address(pairB));
            console.log(unicode"B 풀 reserve0(A):", rB0);
            console.log(unicode"B 풀 reserve1(B):", rB1);
        }

        // 5. FlashSwapArbV2 배포 (factory 주소 주입)
        arb = new FlashSwapArbV2(address(factory));

        console.log("--------------------------------------------");
        console.log(unicode"Factory 주소:", address(factory));
        console.log(unicode"FlashSwapArbV2 주소:", address(arb));
        console.log("============================================");
    }

    function testFlashSwap() public {
        console.log("============================================");
        console.log(unicode"🚀 아비트라지 테스트 시작");

        uint256 amountBorrow = 1_000 ether;
        console.log(unicode"A 풀에서 빌릴 TokenA 양(단위 A):", amountBorrow / 1e18);

        console.log("--------------------------------------------");
        console.log(unicode"startFlashSwap 호출");
        console.log(unicode" - tokenA:", address(tokenA));
        console.log(unicode" - tokenB:", address(tokenB));
        console.log(unicode" - tokenBorrow(TokenA):", address(tokenA));
        console.log(unicode" - otherPair(B 풀):", address(pairB));

        arb.startFlashSwap(
            address(tokenA),
            address(tokenB),
            address(tokenA),
            amountBorrow,
            address(pairB)
        );

        uint256 profit = tokenA.balanceOf(address(this));

        console.log("============================================");
        console.log(unicode"🔥 아비트라지 최종 결과");
        console.log(unicode"테스트 컨트랙트 최종 TokenA 잔고(wei):", profit);
        console.log(unicode"테스트 컨트랙트 최종 TokenA 잔고(단위 A):", profit / 1e18);
        console.log("============================================");

        assertGt(profit, 0, "no profit, arbitrage failed");
    }
}