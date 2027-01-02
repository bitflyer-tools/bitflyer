# frozen_string_literal: true

require_relative 'private/order_string'
require_relative 'private/parent_order_validator'
require_relative 'private/request_number_validator'

module Bitflyer
  module HTTP
    module Private
      class Client # rubocop:disable Metrics/ClassLength
        def initialize(key, secret, decimal_class: nil)
          @connection = Connection.new(key, secret, decimal_class: decimal_class)
        end

        def close
          @connection.close
        end

        def inspect = "#<#{self.class}>"

        def permissions
          @connection.get('/v1/me/getpermissions').body
        end

        def balance
          @connection.get('/v1/me/getbalance').body
        end

        def collateral
          @connection.get('/v1/me/getcollateral').body
        end

        def collateral_history(count: nil, before: nil, after: nil)
          @connection.get('/v1/me/getcollateralhistory', count: count, before: before, after: after).body
        end

        def addresses
          @connection.get('/v1/me/getaddresses').body
        end

        def coin_ins(count: nil, before: nil, after: nil)
          @connection.get('/v1/me/getcoinins', count: count, before: before, after: after).body
        end

        def coin_outs(count: nil, before: nil, after: nil)
          @connection.get('/v1/me/getcoinouts', count: count, before: before, after: after).body
        end

        def bank_accounts
          @connection.get('/v1/me/getbankaccounts').body
        end

        def deposits(count: nil, before: nil, after: nil)
          @connection.get('/v1/me/getdeposits', count: count, before: before, after: after).body
        end

        def withdraw(bank_account_id:, amount:, currency_code: 'JPY', code: nil)
          raise ArgumentError, 'bank_account_id is required' if bank_account_id.nil?
          raise ArgumentError, 'amount is required' if amount.nil?
          raise ArgumentError, 'currency_code is required' if currency_code.nil?

          RequestNumberValidator.validate_json_number(:amount, amount)

          body = {
            currency_code: currency_code,
            bank_account_id: bank_account_id,
            amount: amount,
            code: code
          }
          @connection.post('/v1/me/withdraw', body).body
        end

        def withdrawals(count: nil, before: nil, after: nil, message_id: nil)
          @connection.get(
            '/v1/me/getwithdrawals', count: count, before: before, after: after, message_id: message_id
          ).body
        end

        def send_child_order(
          child_order_type:,
          side:,
          size:,
          product_code: 'BTC_JPY',
          price: nil,
          minute_to_expire: nil,
          time_in_force: 'GTC'
        )
          child_order_type = OrderString.utf8(child_order_type) if child_order_type.is_a?(String)
          validate_send_child_order_params(product_code, child_order_type, side, size, price)
          RequestNumberValidator.validate_json_number(:price, price) unless price.nil?
          RequestNumberValidator.validate_json_number(:size, size)
          RequestNumberValidator.validate_integer(:minute_to_expire, minute_to_expire) unless minute_to_expire.nil?

          body = {
            product_code: product_code,
            child_order_type: child_order_type,
            side: side,
            price: price,
            size: size,
            minute_to_expire: minute_to_expire,
            time_in_force: time_in_force
          }.delete_if { |_, v| v.nil? }
          @connection.post('/v1/me/sendchildorder', body).body
        end

        def cancel_child_order(product_code: 'BTC_JPY', child_order_id: nil, child_order_acceptance_id: nil)
          raise ArgumentError, 'product_code is required' if product_code.nil?

          identifier = order_identifier(
            child_order_id: child_order_id, child_order_acceptance_id: child_order_acceptance_id
          )
          body = { product_code: product_code }.merge(identifier)
          @connection.post('/v1/me/cancelchildorder', body).body
        end

        def send_parent_order(parameters:, order_method: nil, minute_to_expire: nil, time_in_force: 'GTC')
          raise ArgumentError, 'parameters must be an array' unless parameters.is_a?(Array)

          order_method = OrderString.normalize(order_method)
          ParentOrderValidator.validate_parent_order_condition_count(order_method&.to_s || 'SIMPLE', parameters.length)
          body = {
            order_method: order_method,
            minute_to_expire: minute_to_expire,
            time_in_force: time_in_force
          }.delete_if { |_, v| v.nil? }
          RequestNumberValidator.validate_integer(:minute_to_expire, minute_to_expire) unless minute_to_expire.nil?
          normalized_parameters = parameters.map do |condition|
            fields = ParentOrderValidator.normalize_parent_order_condition(condition)
            ParentOrderValidator.validate_parent_order_condition(fields)
            fields
          end
          @connection.post('/v1/me/sendparentorder', body.merge(parameters: normalized_parameters)).body
        end

        def cancel_parent_order(product_code: 'BTC_JPY', parent_order_id: nil, parent_order_acceptance_id: nil)
          raise ArgumentError, 'product_code is required' if product_code.nil?

          identifier = order_identifier(
            parent_order_id: parent_order_id, parent_order_acceptance_id: parent_order_acceptance_id
          )
          body = { product_code: product_code }.merge(identifier)
          @connection.post('/v1/me/cancelparentorder', body).body
        end

        def cancel_all_child_orders(product_code: 'BTC_JPY')
          raise ArgumentError, 'product_code is required' if product_code.nil?

          @connection.post('/v1/me/cancelallchildorders', product_code: product_code).body
        end

        def child_orders( # rubocop:disable Metrics/ParameterLists
          product_code: 'BTC_JPY',
          count: nil,
          before: nil,
          after: nil,
          child_order_state: nil,
          parent_order_id: nil,
          child_order_id: nil,
          child_order_acceptance_id: nil
        )
          query = {
            product_code: product_code,
            count: count,
            before: before,
            after: after,
            child_order_state: child_order_state,
            parent_order_id: parent_order_id,
            child_order_id: child_order_id,
            child_order_acceptance_id: child_order_acceptance_id
          }
          @connection.get('/v1/me/getchildorders', query).body
        end

        def parent_orders(product_code: 'BTC_JPY', count: nil, before: nil, after: nil, parent_order_state: nil)
          query = {
            product_code: product_code,
            count: count,
            before: before,
            after: after,
            parent_order_state: parent_order_state
          }
          @connection.get('/v1/me/getparentorders', query).body
        end

        def parent_order(parent_order_id: nil, parent_order_acceptance_id: nil)
          query = order_identifier(
            parent_order_id: parent_order_id, parent_order_acceptance_id: parent_order_acceptance_id
          )
          @connection.get('/v1/me/getparentorder', query).body
        end

        def executions(
          product_code: 'BTC_JPY',
          count: nil,
          before: nil,
          after: nil,
          child_order_id: nil,
          child_order_acceptance_id: nil
        )
          query = {
            product_code: product_code,
            count: count,
            before: before,
            after: after,
            child_order_id: child_order_id,
            child_order_acceptance_id: child_order_acceptance_id
          }
          @connection.get('/v1/me/getexecutions', query).body
        end

        def each_execution(
          product_code: 'BTC_JPY',
          count: nil,
          before: nil,
          after: nil,
          child_order_id: nil,
          child_order_acceptance_id: nil,
          max_pages: IdPagination::DEFAULT_MAX_PAGES,
          &block
        )
          IdPagination.stream(before, after, max_pages, on_each: block) do |cursor|
            executions(
              product_code: product_code, count: count, before: cursor, after: after,
              child_order_id: child_order_id, child_order_acceptance_id: child_order_acceptance_id
            )
          end
        end

        def balance_history(currency_code: nil, count: nil, before: nil, after: nil)
          query = {
            currency_code: currency_code,
            count: count,
            before: before,
            after: after
          }
          @connection.get('/v1/me/getbalancehistory', query).body
        end

        def each_balance_history(
          currency_code: nil, count: nil, before: nil, after: nil, max_pages: IdPagination::DEFAULT_MAX_PAGES,
          &block
        )
          IdPagination.stream(before, after, max_pages, on_each: block) do |cursor|
            balance_history(currency_code: currency_code, count: count, before: cursor, after: after)
          end
        end

        def positions(product_code: 'FX_BTC_JPY')
          @connection.get('/v1/me/getpositions', product_code: product_code).body
        end

        def trading_commission(product_code: 'BTC_JPY')
          @connection.get('/v1/me/gettradingcommission', product_code: product_code).body
        end

        private

        def validate_send_child_order_params(product_code, child_order_type, side, size, price)
          raise ArgumentError, 'product_code is required' if product_code.nil?

          validate_child_order_type(child_order_type)
          raise ArgumentError, 'side is required' if side.nil?
          raise ArgumentError, 'size is required' if size.nil?
          raise ArgumentError, 'price is required for LIMIT orders' if child_order_type == 'LIMIT' && price.nil?
        end

        def validate_child_order_type(child_order_type)
          case child_order_type
          when String then nil
          when nil then raise ArgumentError, 'child_order_type is required'
          else raise ArgumentError, 'child_order_type must be a String'
          end
        end

        def order_identifier(**identifiers)
          supplied = identifiers.compact
          return supplied if supplied.size == 1

          raise ArgumentError, "Provide exactly one of #{identifiers.keys.join(' or ')}"
        end
      end
    end
  end
end
