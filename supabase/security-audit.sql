-- Diagnóstico somente de leitura para conferir se a migração foi aplicada.
-- Execute no SQL Editor do Supabase e compartilhe o resultado sem dados pessoais.
with checks as (
  select 'view public.settings_public existe' as item,
         to_regclass('public.settings_public') is not null as ok
  union all
  select 'settings_public acessível a anon',
         has_table_privilege('anon', 'public.settings_public', 'select')
  union all
  select 'settings bruta não acessível a anon',
         not has_table_privilege('anon', 'public.settings', 'select')
  union all
  select 'bookings não permite INSERT a anon',
         not has_table_privilege('anon', 'public.bookings', 'insert')
  union all
  select 'bookings.request_id existe',
         exists (select 1 from information_schema.columns where table_schema='public' and table_name='bookings' and column_name='request_id')
  union all
  select 'bookings.request_fingerprint existe',
         exists (select 1 from information_schema.columns where table_schema='public' and table_name='bookings' and column_name='request_fingerprint')
  union all
  select 'bookings.notified_at existe',
         exists (select 1 from information_schema.columns where table_schema='public' and table_name='bookings' and column_name='notified_at')
  union all
  select 'booking_rate_limits existe e tem RLS',
         coalesce((select c.relrowsecurity from pg_class c where c.oid=to_regclass('public.booking_rate_limits')), false)
  union all
  select 'RPC de limite existe',
         to_regprocedure('public.claim_booking_rate_limit(text)') is not null
  union all
  select 'is_admin verifica aal2',
         coalesce(position('aal2' in pg_get_functiondef(to_regprocedure('public.is_admin()'))) > 0, false)
)
select item, ok from checks order by item;
