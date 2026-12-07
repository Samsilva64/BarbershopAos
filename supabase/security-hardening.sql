-- Endurece o acesso público antes de publicar o novo fluxo create-booking.
-- Executar uma vez no Supabase SQL Editor depois de confirmar um backup.

-- A API pública recebe apenas uma projeção sem telefones de barbeiros/gerentes.
create or replace view public.settings_public as
select
  s.id,
  s.phone,
  s.open_hour,
  s.close_hour,
  s.currency,
  s.hero_images,
  s.gallery_images,
  s.services,
  coalesce(
    (
      select jsonb_agg(member.value - 'phone' order by member.ordinality)
      from jsonb_array_elements(coalesce(s.team, '[]'::jsonb)) with ordinality as member(value, ordinality)
    ),
    '[]'::jsonb
  ) as team
from public.settings as s
where s.id = 1;

grant select on public.settings_public to anon, authenticated;

-- A tabela completa só pode ser consultada por administradores autenticados.
revoke select on public.settings from anon, authenticated;
grant select on public.settings to authenticated;
drop policy if exists "settings: todos leem" on public.settings;
drop policy if exists "settings: admins leem" on public.settings;
create policy "settings: admins leem" on public.settings
  for select to authenticated using (public.is_admin());

-- Restringe a função de privilégio elevado aos utilizadores autenticados.
create or replace function public.is_admin()
returns boolean
language sql
security definer
set search_path = ''
stable
as $$
  select exists (
    select 1 from public.admins
    where email = (auth.jwt() ->> 'email')
  ) and (auth.jwt() ->> 'aal') = 'aal2';
$$;
revoke execute on function public.is_admin() from public, anon;
grant execute on function public.is_admin() to authenticated;

-- Reservas de clientes passam pela Edge Function, que valida campos e aplica limite de tentativas.
drop policy if exists "bookings: clientes criam" on public.bookings;
drop policy if exists "bookings: admin cria" on public.bookings;
create policy "bookings: admin cria" on public.bookings
  for insert to authenticated with check (public.is_admin());
revoke insert on public.bookings from anon;
grant insert on public.bookings to authenticated;
alter table public.bookings add column if not exists request_id uuid;
alter table public.bookings add column if not exists request_fingerprint text;
create unique index if not exists bookings_request_id_uidx
  on public.bookings (request_id) where request_id is not null;

-- Limite privado por telefone normalizado (a função recebe HMAC, não o telefone).
create table if not exists public.booking_rate_limits (
  phone_hash text primary key check (phone_hash ~ '^[a-f0-9]{64}$'),
  window_started_at timestamptz not null default now(),
  attempts integer not null default 1 check (attempts > 0)
);
alter table public.booking_rate_limits enable row level security;
revoke all on public.booking_rate_limits from public, anon, authenticated;
grant all on public.booking_rate_limits to service_role;
create index if not exists booking_rate_limits_window_idx
  on public.booking_rate_limits (window_started_at);

create or replace function public.claim_booking_rate_limit(p_phone_hash text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  allowed boolean;
begin
  if p_phone_hash !~ '^[a-f0-9]{64}$' then
    return false;
  end if;

  delete from public.booking_rate_limits
  where window_started_at < now() - interval '2 days';

  insert into public.booking_rate_limits (phone_hash, window_started_at, attempts)
  values (p_phone_hash, now(), 1)
  on conflict (phone_hash) do update
    set attempts = case
          when public.booking_rate_limits.window_started_at < now() - interval '1 hour' then 1
          else public.booking_rate_limits.attempts + 1
        end,
        window_started_at = case
          when public.booking_rate_limits.window_started_at < now() - interval '1 hour' then now()
          else public.booking_rate_limits.window_started_at
        end
  returning attempts <= 5 into allowed;

  return allowed;
end;
$$;
revoke all on function public.claim_booking_rate_limit(text) from public, anon, authenticated;
grant execute on function public.claim_booking_rate_limit(text) to service_role;
