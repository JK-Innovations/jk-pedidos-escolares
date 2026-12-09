-- Panel de Norma: eliminar un período vacío y editar sus fechas y modalidad.
-- Ejecutar completo en el SQL Editor de Supabase (proyecto oavhgokdtohrwifjjiqs).
-- NO está aplicado. No cambia filas existentes, no cambia ningún slug (?p=)
-- y no toca el período de Harder ni el formulario público.
-- No borra pedidos, líneas, entregas ni historial. Si el período tiene
-- alguno, las funciones se niegan y no queda ningún cambio.
-- Se puede volver a ejecutar: las funciones y el trigger se reemplazan.

begin;

-- Motivo por el que un período no se puede borrar. Null = se puede.
-- Pedidos: public.orders.period_id, public.order_lines.period_id y
-- order_lines.group_id de las maestras de ese período (cualquier estado:
-- preorder, active, cancelled). Entregas: public.deliveries.period_id,
-- deliveries.group_id y sus delivery_lines. El historial de pedidos
-- (order_history) tampoco se borra: si apunta al período, se niega.
create or replace function public.period_block_reason(p_period uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_groups uuid[];
  v_exists boolean;
  r record;
begin
  if p_period is null then
    return 'not_found';
  end if;

  select coalesce(array_agg(g.id), '{}'::uuid[])
    into v_groups
  from public.groups g
  where g.period_id = p_period;

  if exists (select 1 from public.orders o where o.period_id = p_period)
     or exists (
       select 1 from public.order_lines l
       where l.period_id = p_period
          or (cardinality(v_groups) > 0 and l.group_id = any (v_groups))
     )
  then
    return 'period_has_orders';
  end if;

  if exists (
    select 1
    from pg_attribute a
    join pg_class c on c.oid = a.attrelid
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relname = 'order_lines'
      and a.attname = 'product_id'
      and a.attnum > 0
      and not a.attisdropped
  ) then
    execute $q$
      select exists (
        select 1
        from public.order_lines l
        where l.product_id in (select id from public.products where period_id = $1)
      )
    $q$ into v_exists using p_period;
    if v_exists then
      return 'period_has_orders';
    end if;
  end if;

  if exists (
    select 1
    from pg_attribute a
    join pg_class c on c.oid = a.attrelid
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relname = 'order_history'
      and a.attname = 'period_id'
      and a.attnum > 0
      and not a.attisdropped
  ) then
    execute 'select exists (select 1 from public.order_history where period_id = $1)'
      into v_exists using p_period;
    if v_exists then
      return 'period_has_orders';
    end if;
  end if;

  if exists (
       select 1 from public.deliveries d
       where d.period_id = p_period
          or (cardinality(v_groups) > 0 and d.group_id = any (v_groups))
     )
     or exists (
       select 1
       from public.delivery_lines dl
       join public.deliveries d on d.id = dl.delivery_id
       where d.period_id = p_period
          or (cardinality(v_groups) > 0 and d.group_id = any (v_groups))
     )
  then
    return 'period_has_deliveries';
  end if;

  -- Cualquier otra tabla que apunte al período y no sea configuración
  -- (prendas, maestras, avance de preparación, registro de fechas) bloquea
  -- el borrado. Así no se elimina historial que esta migración no conoce.
  for r in
    select src.relname as table_name, src_col.attname as column_name
    from pg_constraint con
    join pg_class src on src.oid = con.conrelid
    join pg_namespace srcn on srcn.oid = src.relnamespace
    join pg_class dst on dst.oid = con.confrelid
    join pg_namespace dstn on dstn.oid = dst.relnamespace
    join lateral (
      select con.conkey[i] as src_att, con.confkey[i] as dst_att
      from generate_subscripts(con.conkey, 1) as i
    ) cols on true
    join pg_attribute src_col on src_col.attrelid = src.oid and src_col.attnum = cols.src_att
    join pg_attribute dst_col on dst_col.attrelid = dst.oid and dst_col.attnum = cols.dst_att
    where con.contype = 'f'
      and srcn.nspname = 'public'
      and dstn.nspname = 'public'
      and dst.relname = 'periods'
      and dst_col.attname = 'id'
      and src.relkind = 'r'
      and src.relname <> 'periods'
      and src.relname <> all (array['products', 'groups', 'production_progress', 'period_date_log'])
  loop
    execute format(
      'select exists (select 1 from public.%I where %I = $1)',
      r.table_name, r.column_name
    ) into v_exists using p_period;
    if v_exists then
      if r.table_name in ('deliveries', 'delivery_lines') then
        return 'period_has_deliveries';
      end if;
      return 'period_has_orders';
    end if;
  end loop;

  return null;
end $$;

create or replace function public.periods_block_delete()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_reason text;
begin
  if tg_op is distinct from 'DELETE' then
    raise exception 'forbidden';
  end if;
  v_reason := public.period_block_reason(old.id);
  if v_reason is not null then
    raise exception '%', v_reason;
  end if;
  return old;
end $$;

drop trigger if exists periods_block_delete on public.periods;
create trigger periods_block_delete
  before delete on public.periods
  for each row
  execute function public.periods_block_delete();

create or replace function public.admin_delete_period(p_period uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_reason text;
begin
  if not public.is_admin() then
    raise exception 'forbidden';
  end if;
  if p_period is null or not exists (select 1 from public.periods where id = p_period) then
    raise exception 'not_found';
  end if;

  perform 1 from public.periods where id = p_period for update;
  perform 1 from public.groups where period_id = p_period for update;
  perform 1 from public.products where period_id = p_period for update;

  v_reason := public.period_block_reason(p_period);
  if v_reason is not null then
    raise exception '%', v_reason;
  end if;

  -- Configuración del período vacío. Nunca pedidos, líneas, entregas ni historial.
  delete from public.production_progress where period_id = p_period;
  delete from public.period_date_log where period_id = p_period;
  delete from public.products where period_id = p_period;
  delete from public.groups where period_id = p_period;
  delete from public.periods where id = p_period;
  if not found then
    raise exception 'not_found';
  end if;
exception
  when foreign_key_violation then
    raise exception 'period_not_empty';
end $$;

create or replace function public.admin_update_period(
  p_period uuid,
  p_open date,
  p_close date,
  p_mode text
) returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_slug text;
  v_open date;
  v_close date;
  v_mode text;
  v_next_mode text;
  v_slug_after text;
  v_email text;
begin
  if not public.is_admin() then
    raise exception 'forbidden';
  end if;
  if p_period is null or p_open is null or p_close is null or p_close < p_open then
    raise exception 'dates';
  end if;
  v_next_mode := lower(btrim(coalesce(p_mode, '')));
  if v_next_mode not in ('coord', 'each', 'mixed') then
    raise exception 'invalid_mode';
  end if;

  select slug, open_date, close_date, mode
    into v_slug, v_open, v_close, v_mode
  from public.periods
  where id = p_period
  for update;
  if not found then
    raise exception 'not_found';
  end if;

  -- Solo estas tres columnas. El slug del enlace ?p= no entra en el UPDATE.
  update public.periods
  set open_date = p_open,
      close_date = p_close,
      mode = v_next_mode
  where id = p_period
  returning slug into v_slug_after;

  if v_slug_after is distinct from v_slug then
    raise exception 'slug_protected';
  end if;

  if v_open is distinct from p_open
     or v_close is distinct from p_close
     or v_mode is distinct from v_next_mode
  then
    v_email := left(coalesce(auth.jwt() ->> 'email', ''), 320);
    insert into public.period_date_log (period_id, by_email, detail)
    values (
      p_period,
      v_email,
      v_open::text || ' - ' || v_close::text || ' (' || coalesce(v_mode, '') || ') -> '
        || p_open::text || ' - ' || p_close::text || ' (' || v_next_mode || ')'
    );
  end if;
end $$;

revoke all on function public.period_block_reason(uuid) from public;
revoke all on function public.period_block_reason(uuid) from anon;
revoke all on function public.period_block_reason(uuid) from authenticated;

revoke all on function public.periods_block_delete() from public;
revoke all on function public.periods_block_delete() from anon;
grant execute on function public.periods_block_delete() to authenticated;
grant execute on function public.periods_block_delete() to service_role;

revoke all on function public.admin_delete_period(uuid) from public;
revoke all on function public.admin_delete_period(uuid) from anon;
grant execute on function public.admin_delete_period(uuid) to authenticated;
grant execute on function public.admin_delete_period(uuid) to service_role;

revoke all on function public.admin_update_period(uuid, date, date, text) from public;
revoke all on function public.admin_update_period(uuid, date, date, text) from anon;
grant execute on function public.admin_update_period(uuid, date, date, text) to authenticated;
grant execute on function public.admin_update_period(uuid, date, date, text) to service_role;

comment on function public.admin_delete_period(uuid) is
  'Admin only. Deletes a period and its garments, teachers, preparation rows and date log when it has zero orders of any status and zero deliveries. Refuses otherwise. Never deletes orders or history.';

comment on function public.admin_update_period(uuid, date, date, text) is
  'Admin only. Updates open date, close date and registration mode. Does not change the public slug.';

commit;
