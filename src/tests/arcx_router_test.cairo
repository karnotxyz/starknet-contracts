use snforge_std::{CheatSpan, cheat_caller_address};
use starknet::ContractAddress;
use crate::arcx_router::ArcxRouter::SwapExecuted;
use crate::arcx_router::{IArcxRouterDispatcher, IArcxRouterDispatcherTrait};
use crate::core::Core::Swapped;
use crate::interfaces::core::{ICoreDispatcher, ICoreDispatcherTrait};
use crate::interfaces::extensions::limit_orders::{
    ILimitOrdersDispatcher, ILimitOrdersDispatcherTrait, OrderKey,
};
use crate::interfaces::positions::{IPositionsDispatcher, IPositionsDispatcherTrait};
use crate::tests::helper::{
    Deployer, DeployerTrait, EventLoggerTrait, default_owner, event_logger, set_caller_address,
    set_caller_address_once, stop_caller_address,
};
use crate::tests::mock_erc20::{
    IMockERC20Dispatcher, IMockERC20DispatcherTrait, MockERC20IERC20ImplTrait,
};
use crate::tests::mocks::locker::{Action, ICoreLockerDispatcherTrait};
use crate::types::i129::i129;
use crate::types::keys::PoolKey;

const FEE_BPS: u128 = 100;

fn maker() -> ContractAddress {
    'maker'.try_into().unwrap()
}

fn taker() -> ContractAddress {
    'taker'.try_into().unwrap()
}

fn treasury() -> ContractAddress {
    'treasury'.try_into().unwrap()
}

fn setup() -> (
    Deployer,
    ICoreDispatcher,
    IArcxRouterDispatcher,
    IPositionsDispatcher,
    ILimitOrdersDispatcher,
    IMockERC20Dispatcher,
    IMockERC20Dispatcher,
    OrderKey,
) {
    let mut deployer: Deployer = Default::default();
    let core = deployer.deploy_core();
    let (base, quote) = deployer.deploy_two_mock_tokens();
    let positions = deployer.deploy_positions(core);
    let extension = deployer.deploy_limit_orders(core);
    let limit_orders = ILimitOrdersDispatcher { contract_address: extension.contract_address };
    let router = deployer
        .deploy_arcx_router(
            core, extension.contract_address, quote.contract_address, treasury(), FEE_BPS,
        );

    set_caller_address(positions.contract_address, default_owner());
    positions.set_limit_orders(extension.contract_address);
    stop_caller_address(positions.contract_address);
    set_caller_address(extension.contract_address, default_owner());
    limit_orders.set_swap_router(router.contract_address);
    stop_caller_address(extension.contract_address);

    let order_key = OrderKey {
        token0: base.contract_address,
        token1: quote.contract_address,
        tick: i129 { mag: 0, sign: false },
    };
    base.increase_balance(positions.contract_address, 1000000000000000000);
    set_caller_address_once(positions.contract_address, maker());
    positions.mint_and_place_limit_order(order_key, 1000000000000000000);

    (deployer, core, router, positions, limit_orders, base, quote, order_key)
}

fn fund_and_approve(
    token: IMockERC20Dispatcher,
    router: IArcxRouterDispatcher,
    account: ContractAddress,
    amount: u128,
) {
    token.set_balance(account, amount);
    set_caller_address(token.contract_address, account);
    token.approve(router.contract_address, amount.into());
    stop_caller_address(token.contract_address);
}

#[test]
fn test_quote_matches_buy_and_charges_base_output_after_full_input_swap() {
    let (_, core, router, _, limit_orders, base, quote, order_key) = setup();
    let amount_in = 1000000;
    let quoted = router.quote_exact_in(base.contract_address, quote.contract_address, amount_in);
    fund_and_approve(quote, router, taker(), amount_in);
    let mut logger = event_logger();

    cheat_caller_address(router.contract_address, taker(), CheatSpan::TargetCalls(1));
    let amount_out = router
        .swap_exact_in(base.contract_address, quote.contract_address, amount_in, quoted, taker());

    assert_eq!(amount_out, quoted);
    assert_eq!(quote.balanceOf(treasury()), 0);
    assert_eq!(base.balanceOf(taker()), amount_out.into());
    let fee: u128 = base.balanceOf(treasury()).try_into().unwrap();
    assert(fee > 0, 'BUY_FEE_MISSING');
    let price = core
        .get_pool_price(
            PoolKey {
                token0: order_key.token0,
                token1: order_key.token1,
                fee: 0,
                tick_spacing: 128,
                extension: limit_orders.contract_address,
            },
        );
    let swapped = logger.pop_log::<Swapped>(core.contract_address).unwrap();
    assert_eq!(swapped.params.amount.mag, amount_in);
    assert_eq!(swapped.delta.amount1.mag, amount_in);
    assert_eq!(swapped.delta.amount0.mag, amount_out + fee);
    assert_eq!(fee, (swapped.delta.amount0.mag * FEE_BPS) / 10000);
    assert_eq!(
        logger.pop_log::<SwapExecuted>(router.contract_address),
        Option::Some(
            SwapExecuted {
                caller: taker(),
                base_token: base.contract_address,
                recipient: taker(),
                input_token: quote.contract_address,
                output_token: base.contract_address,
                amount_in,
                amount_out,
                fee,
                sqrt_ratio_after: price.sqrt_ratio,
                tick_after: price.tick,
            },
        ),
    );
}

#[test]
fn test_get_config() {
    let (_, core, router, _, limit_orders, _, quote, _) = setup();
    let config = router.get_config();

    assert_eq!(config.core, core.contract_address);
    assert_eq!(config.extension, limit_orders.contract_address);
    assert_eq!(config.quote_token, quote.contract_address);
    assert_eq!(config.treasury, treasury());
    assert_eq!(config.fee_bps, FEE_BPS);
}

#[test]
#[should_panic(expected: 'QUOTE_FAILED')]
fn test_old_router_is_gated_after_rotation() {
    let (mut deployer, core, router, _, limit_orders, base, quote, _) = setup();
    let replacement = deployer
        .deploy_arcx_router(
            core, limit_orders.contract_address, quote.contract_address, treasury(), FEE_BPS,
        );
    set_caller_address(limit_orders.contract_address, default_owner());
    limit_orders.set_swap_router(replacement.contract_address);
    stop_caller_address(limit_orders.contract_address);

    router.quote_exact_in(base.contract_address, quote.contract_address, 1000);
}

#[test]
fn test_quote_matches_sell_and_charges_quote_output_after_full_input_swap() {
    let (_, core, router, _, limit_orders, base, quote, order_key) = setup();
    fund_and_approve(quote, router, taker(), 1000000);
    cheat_caller_address(router.contract_address, taker(), CheatSpan::TargetCalls(1));
    let base_out = router
        .swap_exact_in(base.contract_address, quote.contract_address, 1000000, 1, taker());

    fund_and_approve(base, router, taker(), base_out);
    let treasury_before = quote.balanceOf(treasury());
    let base_treasury_before = base.balanceOf(treasury());
    let quoted = router.quote_exact_in(base.contract_address, base.contract_address, base_out / 2);
    let mut logger = event_logger();
    cheat_caller_address(router.contract_address, taker(), CheatSpan::TargetCalls(1));
    let quote_out = router
        .swap_exact_in(base.contract_address, base.contract_address, base_out / 2, quoted, taker());

    assert_eq!(quote_out, quoted);
    let fee: u128 = (quote.balanceOf(treasury()) - treasury_before).try_into().unwrap();
    assert(fee > 0, 'SELL_FEE_MISSING');
    assert_eq!(base.balanceOf(treasury()), base_treasury_before);
    let price = core
        .get_pool_price(
            PoolKey {
                token0: order_key.token0,
                token1: order_key.token1,
                fee: 0,
                tick_spacing: 128,
                extension: limit_orders.contract_address,
            },
        );
    let swapped = logger.pop_log::<Swapped>(core.contract_address).unwrap();
    assert_eq!(swapped.params.amount.mag, base_out / 2);
    assert_eq!(swapped.delta.amount0.mag, base_out / 2);
    assert_eq!(swapped.delta.amount1.mag, quote_out + fee);
    assert_eq!(fee, (swapped.delta.amount1.mag * FEE_BPS) / 10000);
    assert_eq!(
        logger.pop_log::<SwapExecuted>(router.contract_address),
        Option::Some(
            SwapExecuted {
                caller: taker(),
                base_token: base.contract_address,
                recipient: taker(),
                input_token: base.contract_address,
                output_token: quote.contract_address,
                amount_in: base_out / 2,
                amount_out: quote_out,
                fee,
                sqrt_ratio_after: price.sqrt_ratio,
                tick_after: price.tick,
            },
        ),
    );
}

#[test]
#[should_panic(expected: 'GATED')]
fn test_untrusted_locker_cannot_swap() {
    let (mut deployer, core, _, _, limit_orders, base, quote, _) = setup();
    let locker = deployer.deploy_locker(core);
    locker
        .call(
            Action::Swap(
                (
                    PoolKey {
                        token0: base.contract_address,
                        token1: quote.contract_address,
                        fee: 0,
                        tick_spacing: 128,
                        extension: limit_orders.contract_address,
                    },
                    crate::interfaces::core::SwapParameters {
                        amount: i129 { mag: 1000, sign: false },
                        is_token1: true,
                        sqrt_ratio_limit: crate::math::ticks::max_sqrt_ratio(),
                        skip_ahead: 0,
                    },
                    locker.contract_address,
                ),
            ),
        );
}

#[test]
#[should_panic(expected: 'GATED')]
fn test_positions_swap_helper_is_not_a_fee_bypass() {
    let (_, _, _, positions, _, base, quote, _) = setup();
    quote.increase_balance(positions.contract_address, 1000);
    set_caller_address_once(positions.contract_address, maker());
    positions
        .swap_to_limit_order_price(
            OrderKey {
                token0: base.contract_address,
                token1: quote.contract_address,
                tick: i129 { mag: 128, sign: false },
            },
            1000,
            maker(),
        );
}
