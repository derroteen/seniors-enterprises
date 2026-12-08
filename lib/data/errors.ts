export interface InsufficientStockDetails {
  product: string;
  size: string;
  color: string;
  requested: number;
  available: number;
}

export class InsufficientStockError extends Error {
  readonly details: InsufficientStockDetails;

  constructor(details: InsufficientStockDetails) {
    super(
      `Only ${details.available} left of ${details.product} (${details.size}, ${details.color}). You asked for ${details.requested}.`,
    );
    this.name = "InsufficientStockError";
    this.details = details;
  }
}

// place_order/reserve_order_stock raise insufficient-stock failures as a JSON
// message so PostgREST can carry the details back to the server.
export function insufficientStockFromMessage(
  message: string | null | undefined,
): InsufficientStockError | null {
  if (!message) {
    return null;
  }

  try {
    const parsed: unknown = JSON.parse(message);
    if (typeof parsed !== "object" || parsed === null) {
      return null;
    }
    const payload = parsed as Record<string, unknown>;
    if (
      payload.error === "insufficient_stock" &&
      typeof payload.product === "string" &&
      typeof payload.size === "string" &&
      typeof payload.color === "string" &&
      typeof payload.requested === "number" &&
      typeof payload.available === "number"
    ) {
      return new InsufficientStockError({
        product: payload.product,
        size: payload.size,
        color: payload.color,
        requested: payload.requested,
        available: payload.available,
      });
    }
  } catch {
    // Not a JSON payload; not a stock error.
  }
  return null;
}
