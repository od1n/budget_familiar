-- ============================================================
-- Migración 021: Endurecimiento de seguridad (auditoría nov 2026)
-- ------------------------------------------------------------
-- Defensiva: corre limpio exista o no la infraestructura de Pago Móvil.
-- 1) Agrega columnas de compra IAP que faltaban en profiles.
-- 2) Índice único del token de compra (anti-reuso entre cuentas).
-- 3) Cierra la vista pending_payment_requests si existe.
-- ============================================================

-- ── 1. Columnas de compra de Google Play que verify-purchase escribe ──────────
-- Sin estas columnas, el registro de la compra IAP fallaba silenciosamente.
ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS gplay_purchase_token text,
  ADD COLUMN IF NOT EXISTS gplay_product_id     text,
  ADD COLUMN IF NOT EXISTS payment_source       text;

-- ── 2. Unicidad del token de compra (defensa en profundidad) ──────────────────
-- Un purchase_token no puede quedar asociado a dos cuentas (replay entre cuentas).
CREATE UNIQUE INDEX IF NOT EXISTS profiles_gplay_token_uq
  ON public.profiles (gplay_purchase_token)
  WHERE gplay_purchase_token IS NOT NULL;

-- ── 3. Vista de pagos: solo administrador (si existe) ─────────────────────────
-- La vista corre con privilegios de su dueño sobre auth.users (correo/teléfono);
-- debe ser exclusiva del editor SQL / service_role. Solo se toca si ya existe.
DO $$
BEGIN
  IF to_regclass('public.pending_payment_requests') IS NOT NULL THEN
    EXECUTE 'REVOKE ALL ON public.pending_payment_requests FROM PUBLIC';
    EXECUTE 'REVOKE ALL ON public.pending_payment_requests FROM anon';
    EXECUTE 'REVOKE ALL ON public.pending_payment_requests FROM authenticated';
  END IF;
END $$;
