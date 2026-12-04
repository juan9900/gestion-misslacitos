-- =====================================================================
-- Miss Lacitoss · avisos en el teléfono (Web Push)
-- Ejecutar en Supabase → SQL Editor. Se puede ejecutar más de una vez.
-- La tarea diaria (al final) se programa SOLO después de comprobar que un aviso de prueba llega.
-- =====================================================================
create extension if not exists pg_net;

-- Claves VAPID: las crea la función "avisos" la primera vez. Nadie más que el servidor las puede leer
-- (RLS activo y sin ninguna regla, y sin permisos para anon ni authenticated).
create table if not exists public.push_config (
  id int primary key default 1 check (id = 1),
  vapid jsonb not null,
  publica text not null,
  ultimo_envio date,
  creado timestamptz not null default now()
);
alter table public.push_config enable row level security;
revoke all on public.push_config from anon, authenticated;

-- Teléfonos que activaron los avisos. Cada cuenta ve y borra solo los suyos.
create table if not exists public.push_subs (
  endpoint text primary key,
  user_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  sub jsonb not null,
  creado timestamptz not null default now()
);
alter table public.push_subs enable row level security;
drop policy if exists ml_subs_ver on public.push_subs;
drop policy if exists ml_subs_crear on public.push_subs;
drop policy if exists ml_subs_cambiar on public.push_subs;
drop policy if exists ml_subs_borrar on public.push_subs;
create policy ml_subs_ver on public.push_subs for select to authenticated using (user_id = auth.uid());
create policy ml_subs_crear on public.push_subs for insert to authenticated with check (user_id = auth.uid() and public.ml_es_miembro());
create policy ml_subs_cambiar on public.push_subs for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid() and public.ml_es_miembro());
create policy ml_subs_borrar on public.push_subs for delete to authenticated using (user_id = auth.uid());
revoke all on public.push_subs from anon;
grant select, insert, update, delete on public.push_subs to authenticated;
-- el servidor (función "avisos") necesita permisos explícitos: el proyecto no da acceso automático a tablas nuevas
grant select, insert, update on public.push_config to service_role;
grant select, delete on public.push_subs to service_role;
grant select on public.miembros to service_role;

-- $ con formato venezolano: 1.234,50
create or replace function public.ml_dinero(c numeric) returns text
language sql immutable as $f$ select '$' || translate(to_char(c / 100.0, 'FM999,999,990.00'), ',.', '.,') $f$;

-- Resumen del día (hora de Caracas). Usa la misma cuenta de "debe" que la app.
create or replace function public.ml_resumen() returns jsonb
language sql stable security definer set search_path = public as $f$
with hoy as (select ((now() at time zone 'America/Caracas')::date)::text as d),
ped as (select id, data from public.registros where coleccion = 'pedidos' and not borrado),
pag as (
  select data->>'pedidoId' as pid, sum((data->>'monto')::numeric) as s
  from public.registros
  where coleccion = 'movs' and not borrado and data->>'tipo' = 'ing' and coalesce(data->>'pedidoId', '') <> ''
  group by 1),
calc as (
  select p.id,
         coalesce((p.data->>'entregado')::boolean, false) as entregado,
         nullif(p.data->>'entrega', '') as entrega,
         coalesce(p.data->>'etapa', '') as etapa,
         greatest(0, coalesce((p.data->>'total')::numeric, 0) - coalesce((p.data->>'pagoPrevio')::numeric, 0) - coalesce(g.s, 0)) as debe
  from ped p left join pag g on g.pid = p.id)
select jsonb_build_object(
  'hoy', (select d from hoy),
  'entregas_hoy', (select count(*) from calc, hoy where not entregado and entrega = hoy.d),
  'atrasados', (select count(*) from calc, hoy where not entregado and entrega < hoy.d),
  'listos', (select count(*) from calc where not entregado and etapa = 'listo'),
  'pendientes', (select count(*) from calc where not entregado),
  'deuda', (select coalesce(sum(debe), 0) from calc),
  'deudoras', (select count(*) from calc where debe > 0),
  'interesadas', (select count(*) from public.registros where coleccion = 'interesadas' and not borrado
                    and not coalesce((data->>'respondida')::boolean, false) and coalesce(data->>'cerrada', '') = ''),
  'compras', (select count(*) from public.registros where coleccion = 'compras' and not borrado
                    and not coalesce((data->>'hecho')::boolean, false)))
$f$;

-- Pedidos sin entregar con el primer nombre de la clienta y lo que lleva (para el aviso de la mañana)
create or replace function public.ml_pend() returns table (quien text, que text, entrega text, etapa text)
language sql stable security definer set search_path = public as $f$
  select coalesce(nullif(split_part(trim(c.data->>'nombre'), ' ', 1), ''), 'Venta rápida'),
         coalesce((p.data->'items'->0->>'cant') || ' ' || (p.data->'items'->0->>'nombre'), 'pedido')
           || case when jsonb_array_length(coalesce(p.data->'items', '[]'::jsonb)) > 1 then ' y más' else '' end,
         nullif(p.data->>'entrega', ''),
         case when p.data->>'etapa' in ('haciendo', 'listo') then p.data->>'etapa' else 'anotado' end
  from public.registros p
  left join public.registros c on c.coleccion = 'clientas' and not c.borrado and c.id = p.data->>'clienteId'
  where p.coleccion = 'pedidos' and not p.borrado and not coalesce((p.data->>'entregado')::boolean, false)
$f$;

-- Reclama el envío de hoy (una sola vez al día, desde las 9 am de Caracas) y arma el texto:
-- qué entregar hoy (con nombres), los atrasados, cómo van los demás y lo que falta cobrar.
create or replace function public.ml_push_reclamar() returns jsonb
language plpgsql security definer set search_path = public as $f$
-- Aviso corto: el título dice lo urgente y el cuerpo cabe en 3 líneas.
--   Hoy: 1 entrega · 10 atrasados
--   Entregar: Hermano (Toallas bordadas)
--   Atrasados: Yusnary, Fany y 8 más
--   16 por hacer · Te deben $152
declare
  ahora timestamp := now() at time zone 'America/Caracas';
  h text := (ahora::date)::text;
  r jsonb; titulo text; lineas text[] := '{}'; estado text[] := '{}';
  nh int; na int; n int; l text; deuda numeric;
begin
  if extract(hour from ahora) < 9 then return jsonb_build_object('enviar', false, 'motivo', 'antes de las 9'); end if;
  update public.push_config set ultimo_envio = ahora::date
   where id = 1 and (ultimo_envio is null or ultimo_envio < ahora::date);
  if not found then return jsonb_build_object('enviar', false, 'motivo', 'ya se envió hoy o faltan claves'); end if;
  r := public.ml_resumen();

  select count(*) into nh from public.ml_pend() where entrega = h;
  select count(*) into na from public.ml_pend() where entrega < h;

  if nh > 0 then
    select string_agg(quien || ' (' || regexp_replace(que, '^1 ', '') || ')', ', ') into l
      from (select quien, que from public.ml_pend() where entrega = h order by quien limit 2) s;
    lineas := lineas || ('Entregar: ' || l || case when nh > 2 then ' y ' || (nh - 2) || ' más' else '' end);
  end if;
  if na > 0 then
    select string_agg(quien, ', ') into l
      from (select quien from public.ml_pend() where entrega < h order by entrega desc limit 2) s;
    lineas := lineas || ('Atrasados: ' || l || case when na > 2 then ' y ' || (na - 2) || ' más' else '' end);
  end if;

  -- última línea: cómo va lo demás, en una sola línea
  select count(*) into n from public.ml_pend() where etapa = 'listo';
  if n > 0 then estado := estado || (n || case when n = 1 then ' listo' else ' listos' end); end if;
  select count(*) into n from public.ml_pend() where etapa = 'haciendo';
  if n > 0 then estado := estado || (n || ' en proceso'); end if;
  select count(*) into n from public.ml_pend() where etapa = 'anotado';
  if n > 0 then estado := estado || (n || ' por hacer'); end if;
  n := (r->>'interesadas')::int;
  if n > 0 then estado := estado || (n || case when n = 1 then ' interesada' else ' interesadas' end); end if;
  deuda := (r->>'deuda')::numeric;
  if deuda > 0 then estado := estado || ('Te deben $' || replace(to_char(round(deuda / 100.0), 'FM999,999,990'), ',', '.')); end if;
  if cardinality(estado) > 0 then lineas := lineas || array_to_string(estado, ' · '); end if;

  if cardinality(lineas) = 0 then return jsonb_build_object('enviar', false, 'motivo', 'nada pendiente hoy'); end if;
  titulo := case
    when nh > 0 or na > 0 then 'Hoy: ' || array_to_string(array_remove(array[
      case when nh > 0 then nh || case when nh = 1 then ' entrega' else ' entregas' end end,
      case when na > 0 then na || case when na = 1 then ' atrasado' else ' atrasados' end end], null), ' · ')
    else 'Hoy no tienes entregas' end;
  return jsonb_build_object('enviar', true, 'titulo', titulo, 'texto', array_to_string(lineas, chr(10)), 'resumen', r);
end $f$;

revoke all on function public.ml_resumen() from public, anon, authenticated;
revoke all on function public.ml_push_reclamar() from public, anon, authenticated;
revoke all on function public.ml_pend() from public, anon, authenticated;
grant execute on function public.ml_pend() to service_role;
grant execute on function public.ml_resumen() to service_role;
grant execute on function public.ml_push_reclamar() to service_role;

-- =====================================================================
-- Tarea diaria: 13:00 UTC = 9:00 am en Venezuela. Ejecutar SOLO esta parte
-- cuando la función "avisos" esté desplegada y un aviso de prueba haya llegado.
-- =====================================================================
-- select cron.unschedule(jobid) from cron.job where jobname = 'ml-avisos-diarios';
-- select cron.schedule('ml-avisos-diarios', '0 13 * * *', $c$
--   select net.http_post(
--     url := 'https://iblrgjsybhphrkcxwdmw.supabase.co/functions/v1/avisos',
--     headers := '{"Content-Type": "application/json"}'::jsonb,
--     body := '{"modo": "diario"}'::jsonb)
-- $c$);

-- Tiempo real: la app se entera al instante cuando otro teléfono cambia un pedido (respeta las reglas de acceso).
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'registros') then
    alter publication supabase_realtime add table public.registros;
  end if;
end $$;
