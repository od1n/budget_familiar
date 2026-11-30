# Auditoría de seguridad — Budget Familiar

**Fecha:** 30 de noviembre de 2026
**Skill aplicada:** `od1n/claude-skills/security-audit` (OWASP Top 10 2025, API Top 10 2023, ASVS 5.0, MASVS, LLM Top 10 2025)
**Modo:** Auditoría (revisión previa a producción) + corrección de fallas confirmadas
**Stack detectado:** Flutter (móvil + Windows) · Supabase (Postgres + RLS + Edge Functions Deno) · Gemini (LLM) · Google Play IAP + LemonSqueezy + Pago Móvil · SQLite/Drift
**Nivel ASVS objetivo:** 2

---

## 1. Resumen de vulnerabilidades

| Severidad | Cantidad |
|---|---|
| Crítica | 0 |
| Alta | 1 |
| Media | 3 |
| Baja | 3 |
| Informativa | 1 |

En términos generales el backend está sólido: RLS activa en las 11 tablas, las funciones de dinero (`set_user_plan`, `approve/reject/submit_payment_request`) están correctamente restringidas a `service_role` (un usuario **no** puede autoaprobarse un plan), no hay secretos en el cliente, no hay SQL concatenado, y el webhook de LemonSqueezy valida firma HMAC con comparación de tiempo constante. El hallazgo más serio es el mismo pendiente desde agosto: `verify-purchase` regala plan de pago mientras no se configure la validación real contra Google.

---

## 2. Modelo de amenazas (resumen)

- **Perfiles de atacante:** usuario autenticado normal (abuso de su propia sesión para escalar a premium), usuario de otro grupo (cruce de datos), atacante con el dispositivo físico / respaldo del teléfono (robo de sesión), inyección por documento en el LLM.
- **Fronteras de confianza:** cada Edge Function, cada RPC `SECURITY DEFINER`, el webhook de pago, la subida del PDF al LLM, y la frontera entre grupos familiares.
- **Top 3 técnicas MITRE ATT&CK aplicables:** T1078 (cuentas válidas / abuso de sesión), T1539 (robo de token de sesión), T1550 (uso de material de autenticación alternativo / replay de token de compra).

---

## 3. Hallazgos detallados

### [ALTA] Bypass de plan de pago en `verify-purchase`
- **Componente:** `supabase/functions/verify-purchase/index.ts`
- **Estándar:** OWASP API6:2023 (Business Flows) · MASVS-IAP · A04 BOPLA · MITRE T1550
- **Estado:** Confirmado (parcialmente mitigado en esta auditoría)
- **Descripción:** La validación del token contra Google Play está *gated*: si el secreto `GOOGLE_PLAY_SA_JSON` no está configurado, `validatePlayPurchase()` devuelve `ok:true` y **omite la verificación**. Antes, además, el `plan_name` y el ciclo se tomaban del cuerpo de la petición.
- **Escenario de explotación:** un usuario autenticado llama a la función con cualquier `purchase_token` y `plan_name:"premium"` → se activa Premium sin haber pagado. También podía reutilizar un token en varias cuentas.
- **Impacto:** pérdida de ingresos; integridad de suscripción rota.
- **Corrección aplicada ahora (defensa en profundidad):** el plan y el ciclo ahora se **derivan del `product_id`**, ignorando lo que mande el cliente; y se bloquea que un mismo `purchase_token` active premium en **otra cuenta** (guarda en código + índice único `profiles_gplay_token_uq` en la migración 021).
- **Corrección pendiente (la de fondo, requiere acción tuya):** configurar el secreto `GOOGLE_PLAY_SA_JSON` con el JSON de una cuenta de servicio con acceso a la Google Play Developer API. Mientras no esté, la validación se sigue saltando por diseño (modo prueba interna).
- **Verificación:** con el secreto puesto, llamar `verify-purchase` con un token falso debe responder `403 invalid_purchase`. Sin el secreto, confirmar que ya no se puede pedir "premium" comprando un producto "family".
- **Esfuerzo:** medio (configuración + cuenta de servicio).

### [MEDIA] Posible exposición de la vista `pending_payment_requests`
- **Componente:** `supabase/migrations/020_pago_movil.sql` (la vista)
- **Estándar:** OWASP API3:2023 (BOPLA / exposición de datos) · A01 · MITRE T1078
- **Estado:** Sospechoso (depende de los privilegios por defecto de tu Supabase)
- **Descripción:** La vista hace JOIN con `auth.users` (correo, teléfono) y corre con los privilegios de su dueño (postgres), **saltándose la RLS** de `payment_requests`. Si el rol `authenticated` tuviera permiso de lectura sobre la vista, cualquier usuario podría ver los reportes de pago y datos de contacto de **todos**.
- **Corrección aplicada ahora:** migración `021_security_hardening.sql` → `REVOKE ALL ... FROM anon, authenticated` sobre la vista. Queda solo para el editor SQL / `service_role`.
- **Verificación:** desde un cliente con sesión normal, `select * from pending_payment_requests` debe fallar por permisos.
- **Esfuerzo:** pequeño (ya hecho; falta correr la migración).

### [MEDIA] Sesión (tokens) guardada en SharedPreferences en texto plano
- **Componente:** `lib/core/services/local_storage_service.dart`, `lib/main.dart`
- **Estándar:** OWASP MASVS-STORAGE · ASVS V8 · MITRE T1539
- **Estado:** Confirmado
- **Descripción:** La sesión de Supabase (incluye access token y **refresh token** de larga duración) se guarda como JSON plano en `SharedPreferences` para evitar el problema de ATL de `flutter_secure_storage` en Windows. En Android eso es almacenamiento privado, pero recuperable en dispositivos con root o vía respaldo; el robo del refresh token da acceso persistente a la cuenta.
- **Corrección recomendada (no aplicada aún, requiere tu visto bueno):** almacenamiento condicional por plataforma — `flutter_secure_storage` (Keystore/Keychain) en Android/iOS y `SharedPreferences` solo en Windows/escritorio. Además, `android:allowBackup="false"` en el manifiesto para que la sesión no entre en los respaldos.
- **Verificación:** en Android, inspeccionar que la sesión no esté en `shared_prefs/*.xml` sino en el almacén seguro.
- **Esfuerzo:** medio (reintroduce la dependencia solo para móvil; por eso lo dejo para que lo apruebes, ya que tú la quitaste a propósito por Windows).

### [BAJA] Conteo de referidos solo local (spoofable)
- **Componente:** `lib/core/services/referral_service.dart`
- **Estándar:** A04 Insecure Design · API6
- **Estado:** Confirmado — bajo impacto hoy
- **Descripción:** El conteo de referidos vive en `SharedPreferences` y es trivial de falsificar. Hoy no otorga ningún beneficio real en el servidor (los caminos de activación de plan están bloqueados a `service_role`), así que el riesgo es bajo. **Pero** si en algún momento conectas "mes gratis" a una activación real, debe moverse a servidor antes, o cualquiera se regalará meses.
- **Corrección recomendada:** registrar el referido en Supabase cuando alguien se une con el código de invitación, y otorgar el beneficio por un camino de servidor.
- **Esfuerzo:** medio.

### [BAJA] Base de datos local SQLite sin cifrar
- **Componente:** `lib/data/local/app_database.dart`
- **Estándar:** MASVS-STORAGE
- **Estado:** Confirmado — aceptable para la fase actual
- **Descripción:** La base local guarda datos financieros sin cifrado (el `PRAGMA key` de SQLCipher está comentado). Se apoya en el aislamiento del sistema operativo. Bien que tiene `foreign_keys=ON` y `journal_mode=WAL`; falta `busy_timeout`.
- **Corrección recomendada:** SQLCipher en móvil cuando el modelo de amenazas lo amerite; agregar `PRAGMA busy_timeout=3000`.
- **Esfuerzo:** pequeño (busy_timeout) / medio (SQLCipher).

### [BAJA] Autorización del emisor en `send-push` (verificar)
- **Componente:** `supabase/functions/send-push/index.ts`
- **Estándar:** API5 BFLA
- **Estado:** Necesita verificación
- **Descripción:** La función obtiene un token de FCM con cuenta de servicio y envía push a los miembros del grupo. Hay que confirmar que **verifica que quien la llama es miembro del grupo destino** (derivando la identidad del JWT) antes de enviar; si no, un usuario podría spamear notificaciones a grupos ajenos.
- **Corrección recomendada:** validar membresía del grupo contra el JWT del emisor antes de enviar.
- **Esfuerzo:** pequeño.

### [INFO] Orden de idempotencia en `bright-function`
- **Componente:** `supabase/functions/bright-function/index.ts`
- **Descripción:** Marca el evento como procesado **antes** de activar el plan; si la activación falla después, el evento queda "procesado" y se pierde la activación. Mejor registrar la idempotencia tras el éxito, o envolver en transacción. Impacto bajo (lo resuelve un reintento del proveedor con otro `event_id`), pero conviene corregirlo.

---

## 4. Lo que está correcto (verificado)

- **RLS**: habilitada en las 11 tablas de usuario; sin tablas abiertas.
- **Funciones de dinero**: `set_user_plan`, `approve_payment_request`, `reject_payment_request` con `REVOKE ... FROM PUBLIC` y **sin** `GRANT` a `authenticated` → solo `service_role`. Un usuario no puede autoaprobarse.
- **`submit_payment_request`**: fija `user_id = auth.uid()` (no lo toma del parámetro) → no se puede reportar a nombre de otro.
- **Webhook LemonSqueezy**: firma HMAC-SHA256 + `timingSafeEqual` + idempotencia por `event_id`.
- **Secretos**: cero claves privadas/`service_role` en el cliente (solo la `anon`/publishable, que es pública por diseño).
- **Inyección**: sin SQL concatenado; el único SQL crudo en el cliente son PRAGMAs fijos.
- **LLM (Gemini)**: identidad por JWT, cuota por feature (OCR 150, voz 150, estados de cuenta 30, insights 50), `thinkingBudget:0` + tope de tokens; la salida se parsea como JSON y se muestra como dato (no como HTML) → sin XSS por IA.
- **`delete-account`**: borra explícitamente las tablas con `group_id` antes de `deleteUser` (corrección de agosto) → cumple supresión.

---

## 5. Pendientes heredados (siguen abiertos)

- **`group_id` TEXT → FK real `uuid ON DELETE CASCADE`**: causa raíz de las huérfanas; el borrado explícito es parche mientras tanto. Migración grande.
- **Validación IAP real**: configurar `GOOGLE_PLAY_SA_JSON` (ver hallazgo ALTA).

---

## 6. Próximos pasos recomendados

1. **Correr la migración 021** (cierra la vista; índice único de token).
2. **Desplegar `verify-purchase`** con el endurecimiento.
3. **Configurar `GOOGLE_PLAY_SA_JSON`** para activar la validación real de compras.
4. Decidir sobre el **almacenamiento seguro de sesión** en móvil (hallazgo MEDIA).
5. Verificar la autorización de `send-push`.
6. Herramientas sugeridas a futuro: `flutter pub outdated --mode=security` en CI, escaneo de secretos (`gitleaks`), y pruebas de RLS automatizadas (consulta cruzada entre grupos = 0 filas).
