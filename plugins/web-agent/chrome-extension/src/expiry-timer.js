//! 单次到期定时器（不轮询）。
//!
//! 到期时只触发一次回调；重新调度会先取消旧定时器。
//! 定时器函数、时钟和回调都可注入，便于用虚拟时钟做轻量单测。

export function createExpiryTimer({
  setTimeoutFn = (fn, delay) => setTimeout(fn, delay),
  clearTimeoutFn = (handle) => clearTimeout(handle),
  now = () => Date.now(),
  onExpire = () => {},
} = {}) {
  let handle = null;
  let scheduledAt = null;

  function cancel() {
    if (handle !== null) {
      clearTimeoutFn(handle);
      handle = null;
    }
    scheduledAt = null;
  }

  function schedule(expiresAt) {
    cancel();
    if (!Number.isFinite(expiresAt)) return null;

    const delay = Math.max(0, expiresAt - now()) + 1;
    scheduledAt = expiresAt;
    handle = setTimeoutFn(() => {
      handle = null;
      scheduledAt = null;
      onExpire();
    }, delay);
    return delay;
  }

  return {
    schedule,
    cancel,
    get active() {
      return handle !== null;
    },
    get scheduledAt() {
      return scheduledAt;
    },
  };
}
