module liquidity::challenge;

use sui::coin::{Self, Coin};
use sui::balance::Balance;
use sui::event;

use liquidity::pool::{Self, CreatePoolCap, Pool};
use liquidity::ctfa::{Self, CTFA, MintCTFA};
use liquidity::ctfb::{Self, CTFB, MintCTFB};
use liquidity::lp::LP;

// --- 常量定义 ---

const EAlreadyClaimed: u64 = 0; // 错误码：空投已被领取
const ENotSolved: u64 = 1;      // 错误码：挑战未被解决
const EAlreadySolved: u64 = 2;  // 错误码：挑战已被解决

// --- 事件定义 ---

/// 获取 flag 时触发的事件。
public struct FlagEvent has copy, drop {
    owner: address,
    flag: bool
}

// --- 结构体定义 ---

/// 挑战的核心结构体。
/// 包含一个流动性池 `pool`，一个 `CTFB` 代币的空投，以及挑战的状态。
public struct Challenge<phantom LP, phantom CTFA, phantom CTFB> has key, store {
    id: UID,
    pool: Pool<LP>, // 关联的有漏洞的流动性池
    airdrop_balance: Balance<CTFB>, // 用于空投的 CTFB 余额
    claimed: bool, // 空投是否已被领取的标志
    success: bool, // 挑战是否已成功的标志
}

// --- 公共函数 ---

/// 获取对池子的不可变引用。
public fun get_pool(challenge: &Challenge<LP, CTFA, CTFB>): &Pool<LP> {
    &challenge.pool
}

/// 获取对池子的可变引用。
public fun get_pool_mut(challenge: &mut Challenge<LP, CTFA, CTFB>): &mut Pool<LP> {
    &mut challenge.pool
}

/// 创建一个新的挑战实例。
/// 这个函数初始化了整个场景。
public fun create_challenge(mint_CTFA: MintCTFA<CTFA>, mint_CTFB: MintCTFB<CTFB>, create_cap: CreatePoolCap<LP>, ctx: &mut TxContext): Challenge<LP, CTFA, CTFB> {
    // 确保代币初始供应量为 0
    assert!(mint_CTFA.get_total_supply() == 0);
    assert!(mint_CTFB.get_total_supply() == 0);
    
    // 铸造初始代币
    let coin_1 = ctfa::mint_for_pool<CTFA>(mint_CTFA, ctx); // 铸造 10,000,000 CTFA
    let mut coin_2 = ctfb::mint_for_pool<CTFB>(mint_CTFB, ctx); // 铸造 20,000,000 CTFB
    
    // 创建一个新的流动性池，并存入 10,000,000 CTFA 和 10,000,000 CTFB
    // 剩下的 10,000,000 CTFB 将用于空投。
    let pool = pool::new(create_cap, coin_1, coin_2.split(10000000, ctx), 1000, vector[6,6], ctx);

    // 创建 Challenge 对象
    let challenge = Challenge<LP, CTFA, CTFB> {
        id: object::new(ctx),
        pool: pool,
        airdrop_balance: coin::into_balance(coin_2), // 剩余的 CTFB 存入空投余额
        claimed: false,
        success: false,
    };
    challenge
}

/// 领取 CTFB 空投。
/// 这是一个迷惑性操作，与解决挑战的核心漏洞无关。
public fun claim_airdrop(challenge: &mut Challenge<LP, CTFA, CTFB>, ctx: &mut TxContext): Coin<CTFB> {
    assert!(!challenge.claimed, EAlreadyClaimed);

    challenge.claimed = true;
    let airdrop = challenge.airdrop_balance.withdraw_all().into_coin(ctx);

    airdrop
}

/// 检查挑战是否已解决。
/// @dev 这是解决挑战的核心目标。
/// 攻击者需要通过利用 `pool.move` 中的漏洞，将池中 `CTFA` 的余额降为 0，
/// 并且确保操作完成时没有正在进行的闪电贷。
public fun is_solved(challenge: &Challenge<LP, CTFA, CTFB>): bool {
    let pool = &challenge.pool;
    let ctfa_balance = pool.balance_of<LP, CTFA>();
    let is_flashloan = pool.is_flashloan();

    // 解决条件：池中 CTFA 余额为 0，且没有正在进行的闪电贷
    ctfa_balance == 0 && is_flashloan == false
}

/// 在满足 `is_solved` 条件后，调用此函数以获取 flag。
public fun get_flag(challenge: &mut Challenge<LP, CTFA, CTFB>, ctx: &mut TxContext) {
    assert!(is_solved(challenge), ENotSolved);
    assert!(!challenge.success, EAlreadySolved);

    challenge.success = true;

    event::emit(FlagEvent {
        owner: ctx.sender(),
        flag: true
    });
}