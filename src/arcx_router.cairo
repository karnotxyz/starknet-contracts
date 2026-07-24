use starknet::ContractAddress;
#[derive(Copy, Drop, Serde)]
pub struct ArcxRouterConfig {
    pub core: ContractAddress,
    pub extension: ContractAddress,
    pub quote_token: ContractAddress,
    pub treasury: ContractAddress,
    pub fee_bps: u128,
}

#[starknet::interface]
pub trait IArcxRouter<TContractState> {
    fn swap_exact_in(
        ref self: TContractState,
        base_token: ContractAddress,
        input_token: ContractAddress,
        amount_in: u128,
        min_amount_out: u128,
        recipient: ContractAddress,
    ) -> u128;

    fn quote_exact_in(
        self: @TContractState,
        base_token: ContractAddress,
        input_token: ContractAddress,
        amount_in: u128,
    ) -> u128;

    fn get_config(self: @TContractState) -> ArcxRouterConfig;
}

#[starknet::contract]
pub mod ArcxRouter {
    use core::array::{Array, ArrayTrait, SpanTrait};
    use core::num::traits::Zero;
    use core::result::ResultTrait;
    use core::traits::Into;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::syscalls::call_contract_syscall;
    use starknet::{ContractAddress, get_caller_address, get_contract_address};
    use crate::components::util::{call_core_with_callback, consume_callback_data, handle_delta};
    use crate::interfaces::core::{ICoreDispatcher, ICoreDispatcherTrait, ILocker, SwapParameters};
    use crate::interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use crate::math::swap::is_price_increasing;
    use crate::math::ticks::{max_sqrt_ratio, min_sqrt_ratio};
    use crate::types::i129::i129;
    use crate::types::keys::PoolKey;
    use super::{ArcxRouterConfig, IArcxRouter};

    const LIMIT_ORDER_TICK_SPACING: u128 = 128;
    const BPS: u256 = 10000;
    const QUOTE_OK: felt252 = selector!("quote_ok");

    #[storage]
    struct Storage {
        core: ICoreDispatcher,
        extension: ContractAddress,
        quote_token: ContractAddress,
        treasury: ContractAddress,
        fee_bps: u128,
    }

    #[derive(Debug, Drop, PartialEq, starknet::Event)]
    pub struct SwapExecuted {
        pub caller: ContractAddress,
        pub base_token: ContractAddress,
        pub recipient: ContractAddress,
        pub input_token: ContractAddress,
        pub output_token: ContractAddress,
        pub amount_in: u128,
        pub amount_out: u128,
        pub fee: u128,
        pub sqrt_ratio_after: u256,
        pub tick_after: i129,
    }

    #[derive(starknet::Event, Drop)]
    #[event]
    pub enum Event {
        SwapExecuted: SwapExecuted,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        core: ICoreDispatcher,
        extension: ContractAddress,
        quote_token: ContractAddress,
        treasury: ContractAddress,
        fee_bps: u128,
    ) {
        assert(extension.is_non_zero(), 'EXTENSION_ZERO');
        assert(quote_token.is_non_zero(), 'QUOTE_ZERO');
        assert(treasury.is_non_zero(), 'TREASURY_ZERO');
        assert(fee_bps < BPS.try_into().unwrap(), 'INVALID_FEE');
        self.core.write(core);
        self.extension.write(extension);
        self.quote_token.write(quote_token);
        self.treasury.write(treasury);
        self.fee_bps.write(fee_bps);
    }

    #[derive(Drop, Serde)]
    struct SwapCallback {
        pool_key: PoolKey,
        input_token: ContractAddress,
        amount_in: u128,
        quote: bool,
    }

    #[abi(embed_v0)]
    impl LockerImpl of ILocker<ContractState> {
        fn locked(ref self: ContractState, id: u32, data: Span<felt252>) -> Span<felt252> {
            let core = self.core.read();
            let callback = consume_callback_data::<SwapCallback>(core, data);
            let is_token1 = callback.input_token == callback.pool_key.token1;
            let delta = core
                .swap(
                    callback.pool_key,
                    SwapParameters {
                        amount: i129 { mag: callback.amount_in, sign: false },
                        is_token1,
                        sqrt_ratio_limit: if is_price_increasing(false, is_token1) {
                            max_sqrt_ratio()
                        } else {
                            min_sqrt_ratio()
                        },
                        skip_ahead: 0,
                    },
                );

            let (amount_in, amount_out, output_token) = if is_token1 {
                (delta.amount1, delta.amount0, callback.pool_key.token0)
            } else {
                (delta.amount0, delta.amount1, callback.pool_key.token1)
            };
            assert(!amount_in.sign && amount_in.mag == callback.amount_in, 'NOT_FILLED');
            assert(amount_out.sign, 'NO_OUTPUT');

            let mut result: Array<felt252> = array![];
            if callback.quote {
                Serde::serialize(@QUOTE_OK, ref result);
                Serde::serialize(@amount_out.mag, ref result);
                panic(result);
            }

            handle_delta(core, callback.input_token, amount_in, get_contract_address());
            handle_delta(core, output_token, amount_out, get_contract_address());
            Serde::serialize(@amount_out.mag, ref result);
            result.span()
        }
    }

    #[generate_trait]
    impl Internal of InternalTrait {
        fn pool_key(self: @ContractState, base_token: ContractAddress) -> PoolKey {
            let quote_token = self.quote_token.read();
            assert(base_token != quote_token, 'BASE_IS_QUOTE');
            let (token0, token1) = if base_token < quote_token {
                (base_token, quote_token)
            } else {
                (quote_token, base_token)
            };
            PoolKey {
                token0,
                token1,
                fee: 0,
                tick_spacing: LIMIT_ORDER_TICK_SPACING,
                extension: self.extension.read(),
            }
        }

        fn input_after_fee(
            self: @ContractState, input_token: ContractAddress, amount_in: u128,
        ) -> (u128, u128) {
            assert(amount_in > 0, 'ZERO_INPUT');
            let fee = if input_token == self.quote_token.read() {
                fee_amount(amount_in, self.fee_bps.read())
            } else {
                0
            };
            (amount_in - fee, fee)
        }

        fn quote_core(
            self: @ContractState, pool_key: PoolKey, input_token: ContractAddress, amount_in: u128,
        ) -> u128 {
            let callback = SwapCallback { pool_key, input_token, amount_in, quote: true };
            let mut input: Array<felt252> = array![];
            Serde::serialize(@callback, ref input);
            let mut lock_input: Array<felt252> = array![];
            Serde::<Array<felt252>>::serialize(@input, ref lock_input);

            let output = call_contract_syscall(
                self.core.read().contract_address, selector!("lock"), lock_input.span(),
            )
                .unwrap_err();
            let mut output = output.span();
            assert(*output.pop_front().expect('NO_QUOTE') == QUOTE_OK, 'QUOTE_FAILED');
            Serde::deserialize(ref output).expect('INVALID_QUOTE')
        }
    }

    #[abi(embed_v0)]
    impl ArcxRouterImpl of IArcxRouter<ContractState> {
        fn swap_exact_in(
            ref self: ContractState,
            base_token: ContractAddress,
            input_token: ContractAddress,
            amount_in: u128,
            min_amount_out: u128,
            recipient: ContractAddress,
        ) -> u128 {
            let quote_token = self.quote_token.read();
            assert(input_token == base_token || input_token == quote_token, 'INVALID_INPUT_TOKEN');
            let (swap_input, input_fee) = self.input_after_fee(input_token, amount_in);
            let caller = get_caller_address();
            assert(
                IERC20Dispatcher { contract_address: input_token }
                    .transferFrom(caller, get_contract_address(), amount_in.into()),
                'TRANSFER_FROM_FAILED',
            );

            let pool_key = self.pool_key(base_token);
            let gross_output = call_core_with_callback(
                self.core.read(),
                @SwapCallback {
                    pool_key,
                    input_token,
                    amount_in: swap_input,
                    quote: false,
                },
            );
            let output_token = if input_token == base_token {
                quote_token
            } else {
                base_token
            };
            let output_fee = if output_token == quote_token {
                fee_amount(gross_output, self.fee_bps.read())
            } else {
                0
            };
            let amount_out = gross_output - output_fee;
            assert(amount_out >= min_amount_out, 'MIN_OUT');

            let quote = IERC20Dispatcher { contract_address: quote_token };
            let fee = input_fee + output_fee;
            if fee > 0 {
                assert(quote.transfer(self.treasury.read(), fee.into()), 'FEE_TRANSFER_FAILED');
            }
            assert(
                IERC20Dispatcher { contract_address: output_token }
                    .transfer(recipient, amount_out.into()),
                'TRANSFER_FAILED',
            );
            let pool_price = self.core.read().get_pool_price(pool_key);
            self.emit(
                SwapExecuted {
                    caller,
                    base_token,
                    recipient,
                    input_token,
                    output_token,
                    amount_in,
                    amount_out,
                    fee,
                    sqrt_ratio_after: pool_price.sqrt_ratio,
                    tick_after: pool_price.tick,
                },
            );
            amount_out
        }

        fn quote_exact_in(
            self: @ContractState,
            base_token: ContractAddress,
            input_token: ContractAddress,
            amount_in: u128,
        ) -> u128 {
            let quote_token = self.quote_token.read();
            assert(input_token == base_token || input_token == quote_token, 'INVALID_INPUT_TOKEN');
            let (swap_input, _) = self.input_after_fee(input_token, amount_in);
            let gross_output = self.quote_core(self.pool_key(base_token), input_token, swap_input);
            if input_token == base_token {
                gross_output - fee_amount(gross_output, self.fee_bps.read())
            } else {
                gross_output
            }
        }

        fn get_config(self: @ContractState) -> ArcxRouterConfig {
            ArcxRouterConfig {
                core: self.core.read().contract_address,
                extension: self.extension.read(),
                quote_token: self.quote_token.read(),
                treasury: self.treasury.read(),
                fee_bps: self.fee_bps.read(),
            }
        }
    }

    fn fee_amount(amount: u128, fee_bps: u128) -> u128 {
        ((amount.into() * fee_bps.into()) / BPS).try_into().unwrap()
    }
}
