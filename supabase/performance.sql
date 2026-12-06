-- Índice para as consultas públicas dos horários de um dia e a lista ordenada do painel.
-- Aplicar uma vez no Supabase > SQL Editor. Não altera dados nem as regras de reservas.
create index if not exists bookings_starts_at_idx
  on public.bookings (starts_at);

-- Atualiza as estatísticas usadas pelo planeador após criar o índice.
analyze public.bookings;
