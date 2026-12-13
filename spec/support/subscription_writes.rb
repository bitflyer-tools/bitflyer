# frozen_string_literal: true

module SubscriptionWrites
  def subscription_registry(websocket)
    websocket.instance_variable_get(:@subscriptions).instance_variable_get(:@registry)
  end

  def subscription_writer(websocket)
    registry = subscription_registry(websocket)
    registry.lock.synchronize { registry.instance_variable_get(:@subscription_writer) }
  end

  def wait_for_subscription_writes(websocket)
    writer = subscription_writer(websocket)
    expect(writer.join(5)).to eq(writer) if writer
  end
end
