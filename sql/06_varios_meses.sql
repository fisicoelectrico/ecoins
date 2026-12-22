-- Asignar varios meses a la vez (una persona o un lote de personas, cada una con sus meses)
-- 1) ec_admin_logros: qué concepto tiene registrado cada persona en cada mes (año actual y anterior), para pintar la cuadrícula.
-- 2) ec_admin_asignar_meses: registra una lista de {persona, concepto, mes}. Las reglas siguen en ec__asignar.
create or replace function public.ec_admin_logros(p_token text)
 returns jsonb language plpgsql security definer set search_path to 'public'
as $function$
declare a ec_personas;
begin
  a := ec__admin(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object('p', m.persona_id, 'c', m.concepto, 'm', to_char(m.mes_logro, 'YYYY-MM')))
    from ec_movimientos m
   where m.tipo = 'ganancia' and m.mes_logro >= (date_trunc('year', current_date) - interval '1 year')::date), '[]'::jsonb);
end $function$;

create or replace function public.ec_admin_asignar_meses(p_token text, p_items jsonb)
 returns jsonb language plpgsql security definer set search_path to 'public'
as $function$
declare a ec_personas; r record; n int; ok int := 0; total int := 0; errores jsonb := '[]'::jsonb; v_nombre text;
begin
  a := ec__admin(p_token);
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'LOTE_VACIO'; end if;
  if jsonb_array_length(p_items) > 1000 then raise exception 'LOTE_MUY_GRANDE'; end if;
  for r in
    select distinct x->>'persona' as persona, lower(trim(x->>'concepto')) as concepto, x->>'mes' as mes,
           case lower(trim(x->>'concepto')) when 'emp' then 2 when 'lidg' then 2 when 'final' then 3 else 1 end as orden
      from jsonb_array_elements(p_items) x
     order by 3, 4, 1, 2
  loop
    begin
      n := ec__asignar(a.id, r.persona::uuid, r.concepto, (r.mes || '-01')::date, null);
      ok := ok + 1; total := total + n;
    exception when others then
      select nombre into v_nombre from ec_personas where id::text = r.persona;
      errores := errores || jsonb_build_object('persona', r.persona, 'nombre', v_nombre, 'concepto', r.concepto, 'mes', r.mes, 'error', sqlerrm);
    end;
  end loop;
  return jsonb_build_object('ok', ok, 'ecoins', total, 'errores', errores);
end $function$;

revoke all on function public.ec_admin_logros(text) from public;
revoke all on function public.ec_admin_asignar_meses(text, jsonb) from public;
grant execute on function public.ec_admin_logros(text) to anon, authenticated;
grant execute on function public.ec_admin_asignar_meses(text, jsonb) to anon, authenticated;
notify pgrst, 'reload schema';
