/**
 * Takes at most one queued target per idle pump. Notifications received while a
 * take is in flight are retried if the take returns null. A target received
 * while a dialog is open is retained until the next idle pump instead of being
 * applied over that dialog.
 */
export function createOpenTargetPump<T>(
  take: () => Promise<T | null>,
  apply: (target: T) => void,
  canTake: () => boolean,
): () => Promise<void> {
  let running = false;
  let requested = false;
  let pendingTarget: T | null = null;

  const pump = async (): Promise<void> => {
    if (running) {
      requested = true;
      return;
    }
    running = true;
    try {
      while (true) {
        requested = false;
        if (pendingTarget) {
          if (!canTake()) return;
          const target = pendingTarget;
          pendingTarget = null;
          apply(target);
          return;
        }
        if (!canTake()) return;
        const target = await take();
        if (target === null) {
          if (requested) continue;
          return;
        }
        if (!canTake()) {
          pendingTarget = target;
          return;
        }
        apply(target);
        return;
      }
    } catch {
      // Leave the target in the backend queue for the next notification.
    } finally {
      running = false;
    }
  };

  return pump;
}
