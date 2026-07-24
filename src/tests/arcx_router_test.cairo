use snforge_std::{CheatSpan, cheat_caller_address};
use starknet::ContractAddress;
use crate::arcx_router::{IArcxRouterDispatcher, IArcxRouterDispatcherTrait};
use crate::interfaces::core::ICoreDispatcher;
use crate::interfaces::extensions::limit_orders::{
    ILimitOrdersDispatcher, ILimitOrdersDispatcherTrait, OrderKey,
};
use crate::interfaces::positions::{IPositionsDispatcher, IPositionsDispatcherTrait};
use crate::tests::helper::{
    Deployer, DeployerTrait, default_owner, set_caller_address, set_caller_address_once,
    stop_caller_address,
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
fn test_quote_matches_buy_and_charges_quote_input() {
    let (_, _, router, _, _, base, quote, _) = setup();
    let amount_in = 1000000;
    let quoted = router.quote_exact_in(base.contract_address, quote.contract_address, amount_in);
    fund_and_approve(quote, router, taker(), amount_in);

    cheat_caller_address(router.contract_address, taker(), CheatSpan::TargetCalls(1));
    let amount_out = router
        .swap_exact_in(base.contract_address, quote.contract_address, amount_in, quoted, taker());

    assert_eq!(amount_out, quoted);
    assert_eq!(quote.balanceOf(treasury()), 10000_u256);
    assert_eq!(base.balanceOf(taker()), amount_out.into());
}

#[test]
fn test_sell_charges_fee_from_quote_output() {
    let (_, _, router, _, _, base, quote, _) = setup();
    fund_and_approve(quote, router, taker(), 1000000);
    cheat_caller_address(router.contract_address, taker(), CheatSpan::TargetCalls(1));
    let base_out = router
        .swap_exact_in(base.contract_address, quote.contract_address, 1000000, 1, taker());

    fund_and_approve(base, router, taker(), base_out);
    let treasury_before = quote.balanceOf(treasury());
    let quoted = router.quote_exact_in(base.contract_address, base.contract_address, base_out / 2);
    cheat_caller_address(router.contract_address, taker(), CheatSpan::TargetCalls(1));
    let quote_out = router
        .swap_exact_in(base.contract_address, base.contract_address, base_out / 2, quoted, taker());

    assert_eq!(quote_out, quoted);
    assert(quote.balanceOf(treasury()) > treasury_before, 'SELL_FEE_MISSING');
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
