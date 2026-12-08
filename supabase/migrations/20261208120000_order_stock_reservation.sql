-- Order stock reservation. Builds on 20261121110000_secure_access_and_storage.sql.
-- Additive and backward compatible: the new column is nullable with no default,
-- and the new functions are only callable by service_role.
BEGIN;

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS stock_reserved_at timestamptz;

COMMENT ON COLUMN public.orders.stock_reserved_at IS
  'Set when variant stock was reserved for this order; cleared in the same transaction that restores the stock.';

-- Creates an order and reserves stock for every line item in one transaction.
-- Prices are computed here from product_variants/products so callers never
-- supply prices. p_items is a JSON array of {"variant_id": uuid, "quantity": int}.
CREATE FUNCTION public.place_order(
  p_user_id uuid,
  p_customer_name text,
  p_email text,
  p_phone text,
  p_delivery_address jsonb,
  p_delivery_fee_kes integer,
  p_items jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_item jsonb;
  v_variant_id uuid;
  v_quantity integer;
  v_line record;
  v_unit_price integer;
  v_subtotal integer := 0;
  v_order_id uuid;
  v_order_items jsonb := '[]'::jsonb;
BEGIN
  IF p_items IS NULL
     OR jsonb_typeof(p_items) <> 'array'
     OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'The order must contain at least one item.'
      USING ERRCODE = '22023';
  END IF;

  IF p_delivery_fee_kes IS NULL OR p_delivery_fee_kes < 0 THEN
    RAISE EXCEPTION 'Delivery fee must be zero or greater.'
      USING ERRCODE = '22023';
  END IF;

  FOR v_item IN
    SELECT item.value
    FROM jsonb_array_elements(p_items) AS item(value)
  LOOP
    v_variant_id := (v_item ->> 'variant_id')::uuid;
    v_quantity := (v_item ->> 'quantity')::integer;

    IF v_variant_id IS NULL
       OR v_quantity IS NULL
       OR v_quantity < 1
       OR v_quantity > 100 THEN
      RAISE EXCEPTION 'Order items are invalid.'
        USING ERRCODE = '22023';
    END IF;

    SELECT
      pv.product_id,
      pv.size,
      pv.color,
      pv.price_override_kes,
      pr.name AS product_name,
      pr.base_price_kes,
      pr.is_active
    INTO v_line
    FROM public.product_variants AS pv
    JOIN public.products AS pr
      ON pr.id = pv.product_id
    WHERE pv.id = v_variant_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'A selected product variant is no longer available.'
        USING ERRCODE = 'P0002';
    END IF;
    IF NOT v_line.is_active THEN
      RAISE EXCEPTION 'A selected product is no longer available.'
        USING ERRCODE = 'P0002';
    END IF;

    v_unit_price := COALESCE(v_line.price_override_kes, v_line.base_price_kes);
    v_subtotal := v_subtotal + v_unit_price * v_quantity;
    v_order_items := v_order_items || jsonb_build_object(
      'product_id', v_line.product_id,
      'variant_id', v_variant_id,
      'product_name_snapshot',
        v_line.product_name || ' (' || v_line.size || ', ' || v_line.color || ')',
      'unit_price_kes', v_unit_price,
      'quantity', v_quantity
    );
  END LOOP;

  INSERT INTO public.orders (
    user_id,
    customer_name,
    email,
    phone,
    delivery_address,
    subtotal_kes,
    delivery_fee_kes,
    total_kes,
    status,
    payment_status,
    paystack_reference
  )
  VALUES (
    p_user_id,
    p_customer_name,
    p_email,
    p_phone,
    p_delivery_address,
    v_subtotal,
    p_delivery_fee_kes,
    v_subtotal + p_delivery_fee_kes,
    'pending',
    'pending',
    NULL
  )
  RETURNING id INTO v_order_id;

  INSERT INTO public.order_items (
    order_id,
    product_id,
    variant_id,
    product_name_snapshot,
    unit_price_kes,
    quantity
  )
  SELECT
    v_order_id,
    item.product_id,
    item.variant_id,
    item.product_name_snapshot,
    item.unit_price_kes,
    item.quantity
  FROM jsonb_to_recordset(v_order_items) AS item(
    product_id uuid,
    variant_id uuid,
    product_name_snapshot text,
    unit_price_kes integer,
    quantity integer
  );

  PERFORM public.reserve_order_stock(v_order_id);

  RETURN v_order_id;
END;
$function$;

-- Decrements stock for every variant on the order and marks the order as
-- reserved. Guarded by stock_reserved_at so it can never run twice for the
-- same reservation. Variant rows are locked FOR UPDATE in variant_id order
-- and each decrement is a conditional update, so concurrent orders cannot
-- oversell. Any failure raises and rolls back the whole transaction.
CREATE FUNCTION public.reserve_order_stock(p_order_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_reserved_at timestamptz;
  v_item record;
  v_line record;
BEGIN
  SELECT stock_reserved_at
  INTO v_reserved_at
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Order not found.'
      USING ERRCODE = 'P0002';
  END IF;
  IF v_reserved_at IS NOT NULL THEN
    RAISE EXCEPTION 'Stock is already reserved for this order.'
      USING ERRCODE = 'P0001';
  END IF;

  FOR v_item IN
    SELECT variant_id, SUM(quantity)::integer AS quantity
    FROM public.order_items
    WHERE order_id = p_order_id
      AND variant_id IS NOT NULL
    GROUP BY variant_id
    ORDER BY variant_id
  LOOP
    SELECT
      pv.size,
      pv.color,
      pv.stock_quantity,
      pr.name AS product_name
    INTO v_line
    FROM public.product_variants AS pv
    JOIN public.products AS pr
      ON pr.id = pv.product_id
    WHERE pv.id = v_item.variant_id
    FOR UPDATE OF pv;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'A product variant on this order no longer exists.'
        USING ERRCODE = 'P0002';
    END IF;
    IF v_line.stock_quantity < v_item.quantity THEN
      RAISE EXCEPTION '%', jsonb_build_object(
        'error', 'insufficient_stock',
        'product', v_line.product_name,
        'size', v_line.size,
        'color', v_line.color,
        'requested', v_item.quantity,
        'available', v_line.stock_quantity
      )::text
      USING ERRCODE = 'P0001';
    END IF;

    UPDATE public.product_variants
    SET stock_quantity = stock_quantity - v_item.quantity
    WHERE id = v_item.variant_id
      AND stock_quantity >= v_item.quantity;

    IF NOT FOUND THEN
      RAISE EXCEPTION '%', jsonb_build_object(
        'error', 'insufficient_stock',
        'product', v_line.product_name,
        'size', v_line.size,
        'color', v_line.color,
        'requested', v_item.quantity,
        'available', v_line.stock_quantity
      )::text
      USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  UPDATE public.orders
  SET stock_reserved_at = now()
  WHERE id = p_order_id;
END;
$function$;

-- Restores stock for an order exactly once: the flag is cleared in the same
-- transaction, so repeat or concurrent calls are no-ops. Orders with
-- stock_reserved_at NULL (created before this feature, or already released)
-- never change stock.
CREATE FUNCTION public.release_order_stock(p_order_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_item record;
BEGIN
  UPDATE public.orders
  SET stock_reserved_at = NULL
  WHERE id = p_order_id
    AND stock_reserved_at IS NOT NULL;

  IF NOT FOUND THEN
    RETURN;
  END IF;

  FOR v_item IN
    SELECT variant_id, SUM(quantity)::integer AS quantity
    FROM public.order_items
    WHERE order_id = p_order_id
      AND variant_id IS NOT NULL
    GROUP BY variant_id
    ORDER BY variant_id
  LOOP
    UPDATE public.product_variants
    SET stock_quantity = stock_quantity + v_item.quantity
    WHERE id = v_item.variant_id;
  END LOOP;
END;
$function$;

-- Keeps stock in sync with order status inside the same transaction as the
-- status update: cancelling releases the reservation; moving a cancelled
-- order back to an active status re-reserves it (failing with a clear
-- insufficient-stock error and aborting the transition when stock is gone).
-- 'refunded' is treated like 'cancelled': stock is not re-reserved for it.
CREATE FUNCTION public.sync_order_stock_reservation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF NEW.status = 'cancelled'
     AND OLD.status IS DISTINCT FROM 'cancelled' THEN
    PERFORM public.release_order_stock(NEW.id);
  ELSIF OLD.status = 'cancelled'
        AND NEW.status IS DISTINCT FROM 'cancelled'
        AND NEW.status IS DISTINCT FROM 'refunded' THEN
    PERFORM public.reserve_order_stock(NEW.id);
  END IF;
  RETURN NEW;
END;
$function$;

CREATE TRIGGER orders_sync_stock_reservation
AFTER UPDATE OF status ON public.orders
FOR EACH ROW
EXECUTE FUNCTION public.sync_order_stock_reservation();

REVOKE ALL ON FUNCTION public.place_order(uuid, text, text, text, jsonb, integer, jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.place_order(uuid, text, text, text, jsonb, integer, jsonb)
  TO service_role;

REVOKE ALL ON FUNCTION public.reserve_order_stock(uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_order_stock(uuid)
  TO service_role;

REVOKE ALL ON FUNCTION public.release_order_stock(uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.release_order_stock(uuid)
  TO service_role;

REVOKE ALL ON FUNCTION public.sync_order_stock_reservation()
  FROM PUBLIC, anon, authenticated, service_role;

COMMIT;
