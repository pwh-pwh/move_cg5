module liquidity::pool;

use std::ascii;
use std::type_name::{Self, TypeName};
use sui::bag::{Self, Bag};
use sui::balance::{Supply, Balance};
use sui::coin::{Self, Coin, CoinMetadata, TreasuryCap};
use sui::package;

// --- 结构体定义 ---

/// 一个一次性的见证 (Witness)，用于确保模块的 `init` 函数只被调用一次。
public struct POOL has drop {}

/// 创建流动性池时需要的权限凭证。
/// 包含用于铸造和管理 LP 代币的 `TreasuryCap`。
public struct CreatePoolCap<phantom LP> has key {
    id: UID,
    lp_treasury_cap: TreasuryCap<LP>,
    lp_coin_metadata: CoinMetadata<LP>,
}

/// 流动性池的核心结构体。
/// @dev VULNERABILITY: 这个池子混合了两种不同的DEX模型。
/// `swap_a_to_b` 函数实现的是恒定乘积模型 (x*y=k)。
/// `add_liquidity` 和 `remove_liquidity` 函数实现的是集中流动性模型。
/// `current_sqrt_price` 在 `swap` 中不会被更新，导致了逻辑不一致和漏洞。
public struct Pool<phantom L> has key, store {
    id: UID,
    creator: address,
    lp_supply: Supply<L>, // LP 代币的供应量
    balances: Bag, // 存储池中各种代币的余额
    type_names: vector<ascii::String>, // 池中支持的代币类型名称
    swap_fee: u64, // 交易手续费
    coin_decimals: vector<u8>, // 代币的小数位数
    lp_decimals: u8, // LP 代币的小数位数
    flashloan: bool, // 闪电贷是否正在进行的标志
    current_sqrt_price: u256, // 当前的根号价格，用于集中流动性计算
}

/// 代表一个流动性提供者的仓位。
public struct LiquidityPosition has key, store {
    id: UID,
    tick_lower: u64, // 流动性区间的下边界 tick
    tick_upper: u64, // 流动性区间的上边界 tick
    liquidity: u256, // 流动性数量
}

/// 闪电贷的收据，用于在还款时进行验证。
public struct FlashReceipt {
    pool_id: ID,
    type_name: ascii::String,
    repay_amount: u64,
}

// --- 常量定义 ---

const FEE_PRECISION: u64 = 100_000; // 费率计算的精度，表示 100%
const FLASHLOAN_FEE: u64 = 5_000; // 闪电贷费率，5%
const ETypeNotFoundInPool: u64 = 0;
const EFlashloanAlreadyInProgress: u64 = 1;
const ERepayAmountMismatch: u64 = 2;
const EPoolIdMismatch: u64 = 3;
const ETypeMismatch: u64 = 4;

// --- 函数定义 ---

/// 模块初始化函数，只在发布时调用一次。
fun init(otw: POOL, ctx: &mut TxContext) {
    package::claim_and_keep(otw, ctx);
}

/// 根据 tick 计算根号价格。
/// @dev 这是一个硬编码的实现，只支持两个特定的 tick。
public fun get_sqrt_price_at_tick(tick: u64): u256 {
    if (tick == 300000) { 60257519765924248467716150 }
    else if (tick == 300200) { 60863087478126617965993239 }
    else { 0 }
}

/// 创建 LP 代币的权限和元数据。
#[allow(lint(self_transfer))]
public fun create_lp_coin<LP: drop>(witness: LP, decimals: u8, ctx: &mut TxContext) {
    let (treasury_cap, coin_metadata) = coin::create_currency<LP>(
        witness,
        decimals,
        b"WLP",
        b"WLP",
        b"weird LP Coin",
        option::none(),
        ctx,
    );
    let createCap = CreatePoolCap<LP> {
        id: object::new(ctx),
        lp_treasury_cap: treasury_cap,
        lp_coin_metadata: coin_metadata,
    };
    transfer::share_object(createCap);
}

/// 创建一个新的流动性池。
public fun new<LP, A, B>(
    create_cap: CreatePoolCap<LP>,
    coin_1: Coin<A>,
    coin_2: Coin<B>,
    swap_fee: u64,
    decimals: vector<u8>,
    ctx: &mut TxContext,
): Pool<LP> {
    let CreatePoolCap { id, lp_treasury_cap, lp_coin_metadata } = create_cap;
    id.delete();
    assert!(lp_treasury_cap.total_supply() == 0, 0);
    let lp_decimals = lp_coin_metadata.get_decimals();
    transfer::public_freeze_object(lp_coin_metadata);

    let type_names = vector[type_name::get<A>().into_string(), type_name::get<B>().into_string()];
    let mut balances = bag::new(ctx);
    balances.add(type_name::get<A>(), coin_1.into_balance());
    balances.add(type_name::get<B>(), coin_2.into_balance());

    Pool<LP> {
        id: object::new(ctx),
        lp_supply: coin::treasury_into_supply(lp_treasury_cap),
        balances: balances,
        type_names: type_names,
        creator: ctx.sender(),
        swap_fee: swap_fee,
        lp_decimals: lp_decimals,
        coin_decimals: decimals,
        flashloan: false,
        // @dev current_sqrt_price 是一个固定的硬编码值，并且在 swap 中不会更新。
        // 这是集中流动性逻辑和恒定乘积逻辑混用的核心问题之一。
        current_sqrt_price: 18956530795606879104,
    }
}

/// 向池中存入一种代币。
public fun deposit<LP, A>(pool: &mut Pool<LP>, coin: Coin<A>) {
    assert!(contains_type<LP, A>(pool) == true, ETypeNotFoundInPool);
    assert!(!pool.flashloan, EFlashloanAlreadyInProgress);
    deposit_internal(pool, coin);
}

/// 查询池中某种代币的余额。
public fun balance_of<LP, A>(pool: &Pool<LP>): u64 {
    pool.balances.borrow<TypeName, Balance<A>>(type_name::get<A>()).value()
}

/// 检查池子当前是否正在进行闪电贷。
public fun is_flashloan<LP>(pool: &Pool<LP>): bool {
    pool.flashloan
}

/// 检查池子是否支持某种代币类型。
public fun contains_type<LP, A>(pool: &Pool<LP>): bool {
    let (type_exists, _) = pool.type_names.index_of(&type_name::get<A>().into_string());
    type_exists
}

/// 将代币 A 兑换为代币 B。
/// @dev VULNERABILITY: 这是一个有严重缺陷的 AMM 公式。
/// 正确的恒定乘积公式应该是 `amount_out = amount_in * balance_out / (balance_in + amount_in)`。
/// 这里的公式 `amount_out = amount_in * balance_out / balance_in` 允许攻击者通过操纵池内资产比例，
/// 以极低的价格换取大量代币，甚至在一次交易中耗尽池中所有的目标代币。
/// 此外，它在计算 `amount_out` 时使用了 `deposit` 之前的余额，这进一步加剧了漏洞。
public fun swap_a_to_b<LP, A, B>(
    pool: &mut Pool<LP>,
    coin_a: Coin<A>,
    ctx: &mut TxContext,
): Coin<B> {
    assert!(contains_type<LP, A>(pool), ETypeNotFoundInPool);
    assert!(contains_type<LP, B>(pool), ETypeNotFoundInPool);
    assert!(!pool.flashloan, EFlashloanAlreadyInProgress);
    let amount_out = coin_a.value() * balance_of<LP, B>(pool) / balance_of<LP, A>(pool);
    let fee = amount_out * pool.swap_fee / FEE_PRECISION;
    deposit<LP, A>(pool, coin_a);
    withdraw_internal(pool, amount_out - fee, ctx)
}

/// 从池中借出闪电贷。
public fun flashloan<LP, A>(
    pool: &mut Pool<LP>,
    amount: u64,
    ctx: &mut TxContext,
): (Coin<A>, FlashReceipt) {
    assert!(contains_type<LP, A>(pool), ETypeNotFoundInPool);
    assert!(!pool.flashloan, EFlashloanAlreadyInProgress);
    pool.flashloan = true;
    let coin = withdraw_internal<LP, A>(pool, amount, ctx);
    let receipt = FlashReceipt {
        pool_id: object::id(pool),
        type_name: type_name::get<A>().into_string(),
        repay_amount: amount * (FEE_PRECISION + FLASHLOAN_FEE) / FEE_PRECISION,
    };
    (coin, receipt)
}

/// 归还闪电贷。
public fun repay_flashloan<LP, A>(pool: &mut Pool<LP>, receipt: FlashReceipt, coin: Coin<A>) {
    let FlashReceipt { pool_id: id, type_name, repay_amount: amount } = receipt;
    assert!(contains_type<LP, A>(pool), ETypeNotFoundInPool);
    assert!(object::id(pool) == id, EPoolIdMismatch);
    assert!(type_name::get<A>().into_string() == type_name, ETypeMismatch);
    assert!(coin::value(&coin) == amount, ERepayAmountMismatch);
    deposit_internal<LP, A>(pool, coin);
    pool.flashloan = false;
}

/// 添加流动性。
/// @dev VULNERABILITY: 这个函数使用了集中流动性模型，但与 `swap` 函数的恒定乘积模型不兼容。
/// `current_sqrt_price` 是固定的，导致 `get_delta_a` 和 `get_delta_b` 的计算结果可被预测和利用。
public fun add_liquidity<LP, A, B>(
    pool: &mut Pool<LP>,
    tick_lower: u64,
    tick_upper: u64,
    liquidity: u256,
    coin_a: Coin<A>,
    coin_b: Coin<B>,
    ctx: &mut TxContext
): LiquidityPosition {
    assert!(contains_type<LP, A>(pool) && contains_type<LP, B>(pool), ETypeNotFoundInPool);
    assert!(!pool.flashloan, EFlashloanAlreadyInProgress);
    assert!(tick_lower < tick_upper, 0);

    let sqrt_price_lower = get_sqrt_price_at_tick(tick_lower);
    let sqrt_price_upper = get_sqrt_price_at_tick(tick_upper);
    let current_sqrt_price = pool.current_sqrt_price;

    let amount_a = get_delta_a(liquidity, sqrt_price_lower, sqrt_price_upper, current_sqrt_price);
    let amount_b = get_delta_b(liquidity, sqrt_price_lower, sqrt_price_upper, current_sqrt_price);

    assert!(coin::value(&coin_a) >= amount_a, 0);
    assert!(coin::value(&coin_b) >= amount_b, 0);
    deposit_internal<LP, A>(pool, coin_a);
    deposit_internal<LP, B>(pool, coin_b);

    LiquidityPosition {
        id: object::new(ctx),
        tick_lower,
        tick_upper,
        liquidity,
    }
}

/// 移除流动性。
/// @dev VULNERABILITY: 这是一个关键的漏洞点。
/// 1. `pool.current_sqrt_price` 是一个固定的低值，导致 `pool.current_sqrt_price < sqrt_price_lower` 条件几乎总是成立。
/// 2. 这使得 `amplified_amount_a` 和 `amplified_amount_b` 的计算总是进入有问题的分支。
/// 3. `delta_price >> 155` 是一个极大的右移操作，导致巨大的精度损失和不可预测的结果，可以被用来提取远超预期的代币数量。
/// 4. 攻击者可以先通过 `swap` 漏洞耗尽池中一种代币（例如 CTFB），使其余额为0。
/// 5. 然后调用此函数，由于 `b_balance` 为0，`final_amount_b` 也将为0，从而只提取 `CTFA`，最终满足 `challenge` 的解决条件。
public fun remove_liquidity<LP, A, B>(
    pool: &mut Pool<LP>,
    position: LiquidityPosition,
    amount: u64,
    ctx: &mut TxContext
): (Coin<A>, Coin<B>) {
    assert!(contains_type<LP, A>(pool) && contains_type<LP, B>(pool), ETypeNotFoundInPool);
    assert!(!pool.flashloan, EFlashloanAlreadyInProgress);

    let LiquidityPosition { id, tick_lower, tick_upper, liquidity } = position;
    object::delete(id);

    let sqrt_price_lower = get_sqrt_price_at_tick(tick_lower);
    let sqrt_price_upper = get_sqrt_price_at_tick(tick_upper);

    let amplified_amount_a = if (pool.current_sqrt_price < sqrt_price_lower) {
        let delta_price = liquidity * (sqrt_price_upper - sqrt_price_lower);
        let delta_price = delta_price >> 155; // VULNERABILITY: 巨大的精度损失
        (delta_price as u64)
    } else {
        get_delta_a(liquidity, sqrt_price_lower, sqrt_price_upper, pool.current_sqrt_price)
    };
    let amplified_amount_b = if (pool.current_sqrt_price < sqrt_price_lower) {
        let delta_price = liquidity * (sqrt_price_upper - sqrt_price_lower);
        let delta_price = delta_price >> 155; // VULNERABILITY: 巨大的精度损失
        (delta_price as u64)
    } else {
        get_delta_b(liquidity, sqrt_price_lower, sqrt_price_upper, pool.current_sqrt_price)
    };
    let final_amount_a = if (amplified_amount_a > amount) { amount } else { amplified_amount_a };
    let a_balance = balance_of<LP, A>(pool);
    let final_amount_a = if (final_amount_a > a_balance) { a_balance } else { final_amount_a };

    let b_balance = balance_of<LP, B>(pool);
    let final_amount_b = if (amplified_amount_b > b_balance) { b_balance } else { amplified_amount_b };

    (withdraw_internal<LP, A>(pool, final_amount_a, ctx), withdraw_internal<LP, B>(pool, final_amount_b, ctx))
}

/// 根据集中流动性模型计算需要提供的代币 A 的数量。
public fun get_delta_a(liquidity: u256, sqrt_price_lower: u256, sqrt_price_upper: u256, current_sqrt_price: u256): u64 {
    let delta_price = if (current_sqrt_price >= sqrt_price_lower && current_sqrt_price < sqrt_price_upper) {
        checked_shlw(liquidity * (sqrt_price_upper - current_sqrt_price), 64)
    } else if (current_sqrt_price < sqrt_price_lower) {
        checked_shlw(liquidity * (sqrt_price_upper - sqrt_price_lower), 64)
    } else {
        0
    };

    let amount_a = delta_price / (current_sqrt_price * sqrt_price_upper);
    (amount_a as u64 + 1) // 加 1 可能是为了处理舍入误差，但也可能引入微小的偏差。
}

/// 根据集中流动性模型计算需要提供的代币 B 的数量。
public fun get_delta_b(liquidity: u256, sqrt_price_lower: u256, sqrt_price_upper: u256, current_sqrt_price: u256): u64 {
    let delta_price = if (current_sqrt_price >= sqrt_price_lower && current_sqrt_price < sqrt_price_upper) {
        liquidity * (current_sqrt_price - sqrt_price_lower)
    } else if (current_sqrt_price >= sqrt_price_upper) {
        liquidity * (sqrt_price_upper - sqrt_price_lower)
    } else {
        0
    };

    let amount_b = delta_price / (sqrt_price_lower * current_sqrt_price);
    amount_b as u64
}

/// 带检查的左移操作，防止溢出。
public fun checked_shlw(value: u256, shift: u8): u256 {
    let max_safe_value = 0xffffffffffffffff << 191;
    assert!(value <= max_safe_value, 0);
    value << shift
}

/// 内部函数，用于向池中存入代币。
fun deposit_internal<LP, A>(pool: &mut Pool<LP>, coin: Coin<A>) {
    if (pool.balances.contains(type_name::get<A>())) {
        pool.balances
            .borrow_mut<TypeName, Balance<A>>(type_name::get<A>())
            .join(coin.into_balance());
    } else {
        pool.balances.add(type_name::get<A>(), coin.into_balance());
    }
}

/// 内部函数，用于从池中取出代币。
fun withdraw_internal<LP, A>(pool: &mut Pool<LP>, amount: u64, ctx: &mut TxContext): Coin<A> {
    assert!(contains_type<LP, A>(pool) == true, ETypeNotFoundInPool);
    pool.balances
        .borrow_mut<TypeName, Balance<A>>(type_name::get<A>())
        .split(amount)
        .into_coin(ctx)
}