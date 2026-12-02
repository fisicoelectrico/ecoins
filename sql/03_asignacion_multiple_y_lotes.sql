-- E-Coins · dic 2026
-- 1) Sustento opcional al asignar (si llega vacío se guarda un texto por defecto).
-- 2) ec_admin_asignar_lote: varios conceptos y/o varias personas en un solo registro.
-- 3) ec_admin_resumen devuelve emp_mes (mes en que la persona fue Empleado del Mes este año) para el poka-yoke del panel.

create or replace function public.ec__asignar(p_admin uuid, p_persona uuid, p_concepto text, p_mes date, p_sustento text)
 returns integer language plpgsql security definer set search_path to 'public'
as $function$
declare
  c ec_conceptos; v_mes date := date_trunc('month', p_mes)::date; v_total int; v_agregado int := 0; v_concepto text := p_concepto; v_gano boolean;
  v_sustento text := coalesce(nullif(trim(p_sustento), ''), 'Registrado desde el panel');
begin
  if not exists(select 1 from ec_personas pe where pe.id = p_persona and pe.activo) then raise exception 'PERSONA_INVALIDA'; end if;
  if exists(select 1 from ec_personas pe where pe.id = p_persona and pe.rol = 'admin' and not pe.es_lider) then raise exception 'ADMIN_NO_GANA'; end if;
  if v_mes > date_trunc('month', current_date)::date then raise exception 'MES_FUTURO'; end if;

  v_gano := exists(select 1 from ec_movimientos m where m.persona_id = p_persona and m.concepto = 'emp' and m.tipo = 'ganancia'
                  and extract(year from m.mes_logro) = extract(year from v_mes) and m.mes_logro < v_mes);
  if v_concepto = 'post' and v_gano then v_concepto := 'honor'; end if;
  if v_concepto = 'honor' and not v_gano then raise exception 'HONOR_SIN_GANAR'; end if;

  select * into c from ec_conceptos k where k.id = v_concepto and k.activo;
  if not found then raise exception 'CONCEPTO_INVALIDO'; end if;

  if v_concepto = 'emp' and exists(select 1 from ec_movimientos m where m.persona_id = p_persona and m.concepto = 'emp'
       and m.tipo = 'ganancia' and extract(year from m.mes_logro) = extract(year from v_mes)) then
    raise exception 'EMP_YA_GANO_ESTE_ANIO';
  end if;
  if v_concepto = 'final' and exists(select 1 from ec_movimientos m where m.persona_id = p_persona and m.concepto = 'final'
       and m.tipo = 'ganancia' and extract(year from m.mes_logro) = extract(year from v_mes)) then
    raise exception 'FINAL_UNA_VEZ_AL_ANIO';
  end if;

  if v_concepto = 'emp' and not exists(select 1 from ec_movimientos m where m.persona_id = p_persona and m.concepto = 'post' and m.mes_logro = v_mes and m.tipo = 'ganancia') then
    v_agregado := v_agregado + ec__asignar(p_admin, p_persona, 'post', v_mes, v_sustento);
  end if;
  if v_concepto = 'lidg' and not exists(select 1 from ec_movimientos m where m.persona_id = p_persona and m.concepto = 'lidc' and m.mes_logro = v_mes and m.tipo = 'ganancia') then
    v_agregado := v_agregado + ec__asignar(p_admin, p_persona, 'lidc', v_mes, v_sustento);
  end if;

  if v_concepto <> 'final' then
    select coalesce(sum(m.cantidad),0) into v_total from ec_movimientos m
      where m.persona_id = p_persona and m.tipo = 'ganancia' and m.mes_logro = v_mes and m.concepto <> 'final';
    if v_total + c.cantidad > ec__cfg_int('tope_mensual') then raise exception 'TOPE_MENSUAL'; end if;
  end if;

  begin
    insert into ec_movimientos(persona_id, tipo, concepto, cantidad, mes_logro, sustento, vence, creado_por)
    values (p_persona, 'ganancia', v_concepto, c.cantidad, v_mes, v_sustento, (current_date + interval '12 months')::date, p_admin);
  exception when unique_violation then
    raise exception 'YA_REGISTRADO';
  end;
  perform ec__notificar(p_persona, '+' || c.cantidad || ' e-coins', c.nombre || ' · ' || to_char(v_mes, 'MM/YYYY'));
  return v_agregado + c.cantidad;
end $function$;

-- Cada combinación persona × concepto se registra por separado: si una falla (tope, ya registrado, etc.)
-- las demás quedan y la falla vuelve en "errores".
create or replace function public.ec_admin_asignar_lote(p_token text, p_personas uuid[], p_conceptos text[], p_mes date, p_sustento text default null)
 returns jsonb language plpgsql security definer set search_path to 'public'
as $function$
declare a ec_personas; pid uuid; con text; n int; ok int := 0; total int := 0; errores jsonb := '[]'::jsonb; v_nombre text;
begin
  a := ec__admin(p_token);
  if coalesce(array_length(p_personas, 1), 0) = 0 or coalesce(array_length(p_conceptos, 1), 0) = 0 then raise exception 'LOTE_VACIO'; end if;
  foreach pid in array p_personas loop
    for con in select x from unnest(p_conceptos) x
               order by case lower(x) when 'emp' then 2 when 'lidg' then 2 when 'final' then 3 else 1 end loop
      begin
        n := ec__asignar(a.id, pid, lower(trim(con)), p_mes, p_sustento);
        ok := ok + 1; total := total + n;
      exception when others then
        select nombre into v_nombre from ec_personas where id = pid;
        errores := errores || jsonb_build_object('persona', pid, 'nombre', v_nombre, 'concepto', con, 'error', sqlerrm);
      end;
    end loop;
  end loop;
  return jsonb_build_object('ok', ok, 'ecoins', total, 'errores', errores);
end $function$;
revoke all on function public.ec_admin_asignar_lote(text, uuid[], text[], date, text) from public;
grant execute on function public.ec_admin_asignar_lote(text, uuid[], text[], date, text) to anon, authenticated;

create or replace function public.ec_admin_resumen(p_token text)
 returns jsonb language plpgsql security definer set search_path to 'public'
as $function$
declare a ec_personas; anio int := extract(year from current_date);
begin
  a := ec__admin(p_token);
  return jsonb_build_object(
    'personas', coalesce((select jsonb_agg(x order by x.nombre) from (
      select pe.id, pe.nombre, pe.documento, pe.proceso, pe.rol, (pe.es_lider or pe.rol = 'lider') as es_lider, pe.activo, pe.debe_cambiar_pin,
        ec__saldo(pe.id) as saldo,
        ec__comprometido(pe.id) as comprometido,
        (select coalesce(sum(case tipo when 'dia' then 1 when 'medio' then 0.5 else 0 end),0) from ec_solicitudes
          where persona_id = pe.id and estado = 'aprobada' and extract(year from fecha) = anio) as dias,
        (select coalesce(sum(cantidad),0) from ec_movimientos where persona_id = pe.id and tipo = 'ganancia' and extract(year from mes_logro) = anio) as ganados_anio,
        (select min(mes_logro) from ec_movimientos where persona_id = pe.id and tipo = 'ganancia' and concepto = 'emp' and extract(year from mes_logro) = anio) as emp_mes,
        (select jsonb_build_object('cantidad', mv.cantidad, 'texto', coalesce(c.nombre, mv.tipo), 'fecha', mv.created_at)
           from ec_movimientos mv left join ec_conceptos c on c.id = mv.concepto
          where mv.persona_id = pe.id order by mv.created_at desc limit 1) as ultimo
      from ec_personas pe) x), '[]'::jsonb),
    'pendientes', coalesce((select jsonb_agg(x order by x.created_at) from (
      select s.id, s.tipo, s.fecha, s.costo, s.visto_bueno_lider, s.created_at, pe.id as persona_id, pe.nombre, pe.proceso,
        ec__saldo(pe.id) as saldo
        from ec_solicitudes s join ec_personas pe on pe.id = s.persona_id where s.estado = 'pendiente') x), '[]'::jsonb),
    'recientes', coalesce((select jsonb_agg(x order by x.resuelto_at desc) from (
      select s.id, s.tipo, s.fecha, s.costo, s.estado, s.resuelto_at, pe.nombre
        from ec_solicitudes s join ec_personas pe on pe.id = s.persona_id
       where s.estado in ('aprobada','rechazada') order by s.resuelto_at desc limit 15) x), '[]'::jsonb),
    'bloqueos', coalesce((select jsonb_agg(b order by b.desde) from ec_bloqueos b where b.hasta >= current_date - 30), '[]'::jsonb),
    'festivos', coalesce((select jsonb_agg(f order by f.fecha) from ec_festivos f where f.fecha between current_date - 30 and current_date + 500), '[]'::jsonb),
    'config', (select jsonb_object_agg(clave, valor) from ec_config),
    'conceptos', (select jsonb_agg(c order by c.orden) from ec_conceptos c),
    'kpis', jsonb_build_object(
      'circulacion', (select coalesce(sum(cantidad),0) from ec_movimientos),
      'pendientes', (select count(*) from ec_solicitudes where estado = 'pendiente'),
      'dias_anio', (select coalesce(sum(case tipo when 'dia' then 1 when 'medio' then 0.5 else 0 end),0) from ec_solicitudes where estado='aprobada' and extract(year from fecha) = anio),
      'emitidos_anio', (select coalesce(sum(cantidad),0) from ec_movimientos where tipo = 'ganancia' and extract(year from mes_logro) = anio)
    )
  );
end $function$;
