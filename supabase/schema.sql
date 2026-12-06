-- BarberShop AOS: base de dados das marcações e das definições.
-- Cola tudo no Supabase > SQL Editor e toca em Run.
-- ANTES de correr: troca 'EMAIL_DO_ADMIN@exemplo.com' pelo email do administrador.
--
-- Se já correste uma versão anterior deste ficheiro, apaga primeiro as tabelas antigas:
--   drop view if exists public.taken_slots, public.busy_slots;
--   drop table if exists public.bookings, public.settings, public.admins cascade;

create extension if not exists btree_gist;

-- 1) Definições do site (uma única linha)
create table if not exists public.settings (
  id int primary key default 1 check (id = 1),
  phone text not null default '245955115048',
  open_hour int not null default 9,
  close_hour int not null default 19,
  currency text not null default 'FCFA',
  hero_images jsonb not null default '[]',
  gallery_images jsonb not null default '[]',
  team jsonb not null default '[]',
  salon_phones jsonb not null default '{}',
  services jsonb not null default '[{"n":"Corte","p":2500,"d":30,"c":"Cabelo"},{"n":"Corte liso","p":3000,"d":45,"c":"Cabelo"},{"n":"Tratamento de Waves","p":3000,"d":30,"c":"Cabelo"},{"n":"Alinhar contornos (zona comum)","p":1500,"d":15,"c":"Cabelo"},{"n":"Barba","p":1500,"d":30,"c":"Cabelo"},{"n":"Caracóis","p":1500,"d":30,"c":"Cabelo"},{"n":"Afro","p":5000,"d":60,"c":"Cabelo"},{"n":"Contornos com aerógrafo","p":500,"d":15,"c":"Pintura","g":"Aerógrafo"},{"n":"Cabelo de barba em preto","p":1000,"d":30,"c":"Pintura","g":"Preto"},{"n":"Cabelo a Pente 1 em preto","p":1000,"d":30,"c":"Pintura","g":"Preto"},{"n":"Cabelo até Pente 4 em preto","p":2000,"d":45,"c":"Pintura","g":"Preto"},{"n":"Cabelo superior a Pente 4 em preto","p":3000,"d":60,"c":"Pintura","g":"Preto","mais":true},{"n":"Cabelo a Pente 1 em amarelo queimado","p":4000,"d":60,"c":"Pintura","g":"Amarelo queimado"},{"n":"Cabelo até Pente 4 em amarelo queimado","p":6000,"d":90,"c":"Pintura","g":"Amarelo queimado"},{"n":"Cabelo superior a Pente 4 em amarelo queimado","p":7500,"d":120,"c":"Pintura","g":"Amarelo queimado","mais":true},{"n":"Cabelo a Pente 1 a branco","p":5000,"d":60,"c":"Pintura","g":"Branco"},{"n":"Cabelo até Pente 4 a branco","p":7000,"d":90,"c":"Pintura","g":"Branco"},{"n":"Cabelo superior a Pente 4 a branco","p":10000,"d":120,"c":"Pintura","g":"Branco","mais":true},{"n":"Cabelo a Pente 1 em outras cores disponíveis","p":7500,"d":60,"c":"Pintura","g":"Outras cores"},{"n":"Cabelo até Pente 4 em outras cores disponíveis","p":10000,"d":90,"c":"Pintura","g":"Outras cores"},{"n":"Cabelo superior a Pente 4 em outras cores disponíveis","p":12000,"d":120,"c":"Pintura","g":"Outras cores","mais":true},{"n":"Em Bissau, até à zona antes do Aeroporto","p":7500,"d":60,"c":"Domicílio","dom":true},{"n":"Entre Quelelé e Gardete","p":10000,"d":60,"c":"Domicílio","dom":true},{"n":"Entre o Aeroporto e Safim/Bissalanca","p":10000,"d":60,"c":"Domicílio","mais":true,"dom":true}]'
);
insert into public.settings (id) values (1) on conflict (id) do nothing;

-- 2) Marcações (hora local de Bissau, que é igual à hora UTC)
create table if not exists public.bookings (
  id uuid primary key default gen_random_uuid(),
  request_id uuid,
  request_fingerprint text,
  created_at timestamptz not null default now(),
  service text not null,
  professional text not null default 'geral',
  starts_at timestamp not null,
  ends_at timestamp not null,
  name text not null,
  phone text not null,
  email text,
  price numeric,
  payment text,
  notified_at timestamptz,
  salon text check (salon in ('lago','mercado')),
  status text not null default 'pendente'
    check (status in ('pendente','confirmada','cancelada','bloqueado')),
  check (ends_at > starts_at),
  -- Impede duas marcações sobrepostas para o mesmo profissional (as canceladas libertam a hora)
  constraint bookings_no_overlap
    exclude using gist (professional with =, tsrange(starts_at, ends_at) with &&)
    where (status <> 'cancelada')
);
create unique index if not exists bookings_request_id_uidx
  on public.bookings (request_id) where request_id is not null;

-- 3) Quem é administrador
create table if not exists public.admins (email text primary key);
insert into public.admins (email) values ('EMAIL_DO_ADMIN@exemplo.com') on conflict do nothing;
alter table public.admins enable row level security; -- sem políticas: ninguém lê pela API

create or replace function public.is_admin()
returns boolean language sql security definer set search_path = '' stable as $$
  select (auth.jwt() ->> 'aal') = 'aal2'
    and exists (select 1 from public.admins where email = (auth.jwt() ->> 'email'));
$$;
revoke execute on function public.is_admin() from public, anon;
grant execute on function public.is_admin() to authenticated;

-- 4) Horas ocupadas, sem mostrar nomes nem telefones
create or replace view public.busy_slots as
  select professional, starts_at, ends_at
  from public.bookings
  where status <> 'cancelada' and ends_at > (now() at time zone 'utc') - interval '1 day';
grant select on public.busy_slots to anon, authenticated;

-- 5) Regras de acesso (Row Level Security)
alter table public.settings enable row level security;
alter table public.bookings enable row level security;

create policy "settings: admins leem" on public.settings
  for select to authenticated using (public.is_admin());
create policy "settings: admin altera" on public.settings
  for update to authenticated using (public.is_admin()) with check (public.is_admin());

create policy "bookings: admin cria" on public.bookings
  for insert to authenticated with check (public.is_admin());
create policy "bookings: admin le" on public.bookings
  for select to authenticated using (public.is_admin());
create policy "bookings: admin altera" on public.bookings
  for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "bookings: admin apaga" on public.bookings
  for delete to authenticated using (public.is_admin());

-- 6) Permissões da Data API (as regras acima, em Row Level Security, continuam a mandar)
grant select on public.settings to authenticated;
grant update on public.settings to authenticated;
grant insert on public.bookings to authenticated;
grant select, update, delete on public.bookings to authenticated;

-- Projeção pública: telefones privados da equipa e dos gerentes nunca saem da base.
create or replace view public.settings_public as
select
  s.id, s.phone, s.open_hour, s.close_hour, s.currency,
  s.hero_images, s.gallery_images, s.services,
  coalesce(
    (select jsonb_agg(member.value - 'phone' order by member.ordinality)
     from jsonb_array_elements(coalesce(s.team, '[]'::jsonb)) with ordinality as member(value, ordinality)),
    '[]'::jsonb
  ) as team
from public.settings as s
where s.id = 1;
grant select on public.settings_public to anon, authenticated;

-- Limitador privado usado somente pela Edge Function create-booking.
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
returns boolean language plpgsql security definer set search_path = '' as $$
declare allowed boolean;
begin
  if p_phone_hash !~ '^[a-f0-9]{64}$' then return false; end if;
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

-- 7) Slide da página inicial (fotos): corre também o ficheiro update-slide.sql
