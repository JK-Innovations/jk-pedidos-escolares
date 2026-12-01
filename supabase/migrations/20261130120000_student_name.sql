-- Nombre y apellido del alumno, solo en pedidos nuevos.
-- Ejecutar completo en el SQL Editor de Supabase (proyecto oavhgokdtohrwifjjiqs).
-- NO está aplicado. No borra filas ni reescribe pedidos ya guardados:
-- la columna nace nula, así que los pedidos viejos siguen igual.
-- Un envío sin student_name (formulario anterior) sigue funcionando.
-- Un envío nuevo manda student_name por línea. En ropa escolar el formulario
-- lo exige; en ropa de personal puede ir vacío.
-- No toca fotos, el bucket product-photos, el slug de Harder ni el correo.
-- Se puede volver a ejecutar: la columna y el trigger se reemplazan,
-- y public_submit_order solo se renombra a public_submit_order_core la primera vez.

begin;

alter table public.order_lines
  add column if not exists student_name text;

alter table public.order_lines
  drop constraint if exists order_lines_student_name_len;

alter table public.order_lines
  add constraint order_lines_student_name_len
  check (
    student_name is null
    or (
      char_length(student_name) between 1 and 120
      and student_name = btrim(student_name)
      and student_name !~ '[[:cntrl:]]'
    )
  );

comment on column public.order_lines.student_name is
  'Nombre y apellido del alumno. Nulo en pedidos anteriores y cuando la prenda de personal no lleva alumno.';

-- El envío original inserta la línea sin esta columna. Esta cola temporal,
-- visible solo en la transacción del envío, le pone el nombre en el mismo
-- INSERT y en el mismo orden. Sin la cola (pedidos viejos u otros INSERT),
-- no cambia el valor que ya traiga la fila.
create or replace function public.order_lines_set_student_name()
returns trigger
language plpgsql
set search_path = public
as $$
declare
  v_name text;
begin
  if new.student_name is not null then
    new.student_name := nullif(btrim(new.student_name), '');
    return new;
  end if;
  if to_regclass('pg_temp.jk_student_queue') is null then
    return new;
  end if;
  update pg_temp.jk_student_queue q
     set consumed = true
   where q.n = (
     select n
     from pg_temp.jk_student_queue
     where not consumed
     order by n
     limit 1
   )
  returning q.student_name into v_name;
  if found then
    new.student_name := v_name;
  end if;
  return new;
end $$;

drop trigger if exists order_lines_student_name on public.order_lines;
create trigger order_lines_student_name
  before insert on public.order_lines
  for each row
  execute function public.order_lines_set_student_name();

do $mig$
declare
  v_ident text;
  v_args text;
  v_result text;
  v_src text;
  v_owner name;
  v_sql text;
begin
  select pg_get_function_identity_arguments(p.oid),
         pg_get_function_arguments(p.oid),
         pg_get_function_result(p.oid),
         pg_get_functiondef(p.oid),
         pg_get_userbyid(p.proowner)
    into v_ident, v_args, v_result, v_src, v_owner
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public'
    and p.proname = 'public_submit_order';

  if v_src is null then
    raise exception 'public_submit_order no existe';
  end if;
  if v_result is distinct from 'jsonb' then
    raise exception 'public_submit_order devuelve %. Se esperaba jsonb y no se cambió la función.', v_result;
  end if;
  if v_args !~ 'p_slug ' or v_args !~ 'p_request_key ' or v_args !~ 'p_name '
     or v_args !~ 'p_role ' or v_args !~ 'p_contact ' or v_args !~ 'p_lines ' then
    raise exception 'Firma inesperada de public_submit_order (%). No se cambió la función.', v_args;
  end if;

  if position('jk_student_queue' in v_src) = 0
     and not exists (
       select 1
       from pg_proc p
       join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public'
         and p.proname = 'public_submit_order_core'
     ) then
    execute format(
      'alter function public.public_submit_order(%s) rename to public_submit_order_core',
      v_ident
    );
  end if;

  if not exists (
    select 1
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname = 'public_submit_order_core'
  ) then
    raise exception 'No se encontró public_submit_order_core. No se reemplazó el envío.';
  end if;

  v_sql := format($fn$
create or replace function public.public_submit_order(%s)
returns %s
language plpgsql
security definer
set search_path = public
as $body$
declare
  v_line jsonb;
  v_name text;
  v_cat text;
  v_pid text;
  v_i int := 0;
  v_out jsonb;
begin
  create temporary table if not exists jk_student_queue (
    n int primary key,
    student_name text,
    consumed boolean not null default false
  ) on commit drop;
  truncate jk_student_queue;

  if p_lines is not null and jsonb_typeof(p_lines) = 'array' then
    for v_line in select value from jsonb_array_elements(p_lines)
    loop
      v_i := v_i + 1;
      v_name := null;
      v_cat := null;
      if jsonb_typeof(v_line) = 'object' then
        v_name := nullif(btrim(coalesce(v_line ->> 'student_name', '')), '');
        if v_name is not null and (char_length(v_name) > 120 or v_name ~ '[[:cntrl:]]') then
          raise exception 'student_name_invalid';
        end if;
        v_pid := nullif(v_line ->> 'product_id', '');
        if v_pid is not null and v_pid ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
          select p.category into v_cat
          from public.products p
          where p.id = v_pid::uuid;
        end if;
        if (v_line ? 'student_name') and v_name is null and v_cat = 'school' then
          raise exception 'student_name_required';
        end if;
      end if;
      insert into jk_student_queue (n, student_name) values (v_i, v_name);
    end loop;
  end if;

  v_out := public.public_submit_order_core(
    p_slug => p_slug,
    p_request_key => p_request_key,
    p_name => p_name,
    p_role => p_role,
    p_contact => p_contact,
    p_lines => p_lines
  );
  return v_out;
end
$body$
$fn$, v_args, v_result);

  execute v_sql;

  execute format(
    'alter function public.public_submit_order(%s) owner to %I',
    v_ident, v_owner
  );
  execute format(
    'revoke all on function public.public_submit_order(%s) from public',
    v_ident
  );
  execute format(
    'grant execute on function public.public_submit_order(%s) to anon, authenticated, service_role',
    v_ident
  );
  execute format(
    'revoke all on function public.public_submit_order_core(%s) from public, anon, authenticated',
    v_ident
  );
  execute format(
    'grant execute on function public.public_submit_order_core(%s) to service_role',
    v_ident
  );
end
$mig$;

commit;
