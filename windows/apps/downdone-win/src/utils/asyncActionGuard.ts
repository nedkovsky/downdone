/**
 * Serializes a user-facing async action. The pending flag is set synchronously
 * before the action starts, so a second click in the same tick cannot start a
 * duplicate operation. The flag is always cleared when the action settles.
 */
export interface AsyncActionGuard {
  readonly pending: boolean;
  /** Runs the action once; returns false when another run is still pending. */
  run(action: () => Promise<unknown>): Promise<boolean>;
}

export function createAsyncActionGuard(): AsyncActionGuard {
  let pending = false;
  return {
    get pending() {
      return pending;
    },
    async run(action) {
      if (pending) return false;
      pending = true;
      try {
        await action();
        return true;
      } finally {
        pending = false;
      }
    },
  };
}
