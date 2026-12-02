# frozen_string_literal: true

# @type var client: Bitflyer::HTTP::Private::Client
client = Bitflyer.http_private_client('test_key', 'test_secret')
client.send_child_order(child_order_type: 'MARKET', side: 'BUY', size: 1, time_in_force: nil)
client.send_parent_order(
  parameters: [{ product_code: 'BTC_JPY', condition_type: 'MARKET', side: 'BUY', size: 1 }],
  time_in_force: nil
)
