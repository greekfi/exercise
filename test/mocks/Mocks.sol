// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @dev Plain ERC20 with public mint.
contract MockERC20 {
    string public name;
    string public symbol;
    uint8 public immutable decimals;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    constructor(string memory n, string memory s, uint8 d) {
        name = n;
        symbol = s;
        decimals = d;
    }

    function mint(address to, uint256 amount) public virtual {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function burn(address from, uint256 amount) internal {
        balanceOf[from] -= amount;
        totalSupply -= amount;
        emit Transfer(from, address(0), amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) public virtual returns (bool) {
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) allowance[from][msg.sender] = a - amount;
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) internal virtual {
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

/// @dev The Greek factory's role in exercise: the registry of receipts, the transfer hub the receipt pulls
///      the consideration through (so payers approve the factory), and the holders' operator permissions.
contract MockGreekFactory {
    mapping(address => bool) public receipts;
    mapping(address account => mapping(address operator => uint256 mask)) public permissions;

    error InvalidAddress();

    function addPermissions(address operator, uint256 mask) external {
        permissions[msg.sender][operator] |= mask;
    }

    function create(MockERC20 coll, MockERC20 cons, uint256 strike, bool isPut, uint256 expiry, uint256 window)
        external
        returns (MockOption opt)
    {
        MockReceipt r = new MockReceipt(address(this), coll, cons, strike);
        opt = new MockOption(address(this), r, isPut, expiry, expiry + window);
        r.setOption(address(opt));
        receipts[address(r)] = true;
    }

    function transferFrom(address from, address to, uint256 amount, address token) external returns (bool) {
        if (!receipts[msg.sender]) revert InvalidAddress();
        return MockERC20(token).transferFrom(from, to, amount);
    }
}

contract MockReceipt {
    MockGreekFactory public immutable factory;
    MockERC20 public immutable collateral;
    MockERC20 public immutable consideration;
    uint256 public immutable strike;
    address public option;

    constructor(address f, MockERC20 coll, MockERC20 cons, uint256 k) {
        factory = MockGreekFactory(f);
        collateral = coll;
        consideration = cons;
        strike = k;
    }

    function setOption(address o) external {
        require(option == address(0));
        option = o;
    }

    /// @dev Receipt.toConsideration from greekfi/contracts c7200d4.
    function toConsideration(uint256 amount, bool roundUp) public view returns (uint256) {
        uint8 cd = consideration.decimals();
        uint8 kd = collateral.decimals();
        (uint256 numer, uint256 denom) = cd > kd ? (10 ** (cd - kd), uint256(1)) : (uint256(1), 10 ** (kd - cd));
        uint256 num = amount * strike * numer;
        uint256 den = 1e18 * denom;
        return roundUp ? (num + den - 1) / den : num / den;
    }

    function exercise(address account, uint256 amount) external {
        require(msg.sender == option, "only option");
        factory.transferFrom(account, address(this), toConsideration(amount, true), address(consideration));
        collateral.transfer(account, amount);
    }
}

/// @dev The long side: ERC20 whose decimals are the collateral's, exercisable in [expiry, deadline].
contract MockOption is MockERC20 {
    address public immutable factory;
    MockReceipt public immutable receiptC;
    bool public immutable isPut;
    uint256 public immutable expirationDate;
    uint256 public immutable exerciseDeadline;

    error InvalidExercise();
    error ExerciseWindowClosed();
    error Unauthorized();

    uint256 constant PERM_EXERCISE = 1 << 4;

    constructor(address f, MockReceipt r, bool put, uint256 expiry, uint256 deadline)
        MockERC20("OPTE", "OPTE", r.collateral().decimals())
    {
        factory = f;
        receiptC = r;
        isPut = put;
        expirationDate = expiry;
        exerciseDeadline = deadline;
    }

    function receipt() external view returns (address) {
        return address(receiptC);
    }

    function collateral() external view returns (address) {
        return address(receiptC.collateral());
    }

    function consideration() external view returns (address) {
        return address(receiptC.consideration());
    }

    /// @dev Writer deposits `amount` collateral and `to` gets the longs.
    function write(address to, uint256 amount) external {
        receiptC.collateral().transferFrom(msg.sender, address(receiptC), amount);
        mint(to, amount);
    }

    /// @dev Option.exerciseFor from greekfi/contracts tag 1.3: burns the holder's longs, the caller pays the
    ///      strike and gets the collateral.
    function exerciseFor(address holder, uint256 amount) external returns (uint256) {
        if (block.timestamp < expirationDate) revert InvalidExercise();
        if (block.timestamp > exerciseDeadline) revert ExerciseWindowClosed();
        if (msg.sender != holder && MockGreekFactory(factory).permissions(holder, msg.sender) & PERM_EXERCISE == 0) {
            revert Unauthorized();
        }
        burn(holder, amount);
        receiptC.exercise(msg.sender, amount);
        return amount;
    }
}

interface IUniswapV3SwapCallback {
    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata data) external;
}

/// @dev A v3-style pool at a fixed price with v3's swap semantics: pay out first, call back with the
///      deltas (positive = owed to the pool), then check the input arrived. `amountSpecified > 0` is exact
///      input. Price is raw token1 per raw token0 = num/den; fee in ppm. `maxOut` caps a fill to model a
///      pool running out of liquidity (v3 then fills partially rather than reverting).
contract MockV3Pool {
    address public immutable token0;
    address public immutable token1;
    uint256 public immutable num;
    uint256 public immutable den;
    uint256 public immutable fee;
    uint256 public maxOut = type(uint256).max;
    bool public replay; // call back a second time after a successful swap

    constructor(address t0, address t1, uint256 n, uint256 d, uint256 feePpm) {
        (token0, token1, num, den, fee) = (t0, t1, n, d, feePpm);
    }

    function setMaxOut(uint256 m) external {
        maxOut = m;
    }

    function setReplay(bool r) external {
        replay = r;
    }

    function swap(address to, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        (uint256 amtIn, uint256 amtOut) = _amounts(zeroForOne, amountSpecified);
        (address tin, address tout) = zeroForOne ? (token0, token1) : (token1, token0);
        uint256 before = MockERC20(tin).balanceOf(address(this));
        MockERC20(tout).transfer(to, amtOut);
        (amount0, amount1) = zeroForOne ? (int256(amtIn), -int256(amtOut)) : (-int256(amtOut), int256(amtIn));
        IUniswapV3SwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
        require(MockERC20(tin).balanceOf(address(this)) >= before + amtIn, "IIA");
        if (replay) IUniswapV3SwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
    }

    function _amounts(bool zeroForOne, int256 amountSpecified) private view returns (uint256 amtIn, uint256 amtOut) {
        (uint256 pn, uint256 pd) = zeroForOne ? (num, den) : (den, num); // out per in
        if (amountSpecified > 0) {
            amtIn = uint256(amountSpecified);
            amtOut = amtIn * (1e6 - fee) / 1e6 * pn / pd;
            if (amtOut > maxOut) {
                amtIn = amtIn * maxOut / amtOut;
                amtOut = maxOut;
            }
        } else {
            amtOut = uint256(-amountSpecified);
            if (amtOut > maxOut) amtOut = maxOut;
            amtIn = _divUp(_divUp(amtOut * pd, pn) * 1e6, 1e6 - fee);
        }
    }

    function _divUp(uint256 a, uint256 b) private pure returns (uint256) {
        return (a + b - 1) / b;
    }
}
