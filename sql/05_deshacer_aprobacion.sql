-- Deshacer una solicitud ya aprobada (canje en dinero aún no pagado, o día libre que no ha llegado)
alter table ec_solicitudes drop constraint if exists ec_solicitudes_estado_check;
alter table ec_solicitudes add constraint ec_solicitudes_estado_check
  check (estado in ('pendiente','aprobada','rechazada','cancelada','revertida'));

create or replace function ec_admin_revertir(p_token text, p_id bigint, p_motivo text)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare a ec_personas; s ec_solicitudes; mv ec_movimientos; txt text;
begin
  a := ec__admin(p_token);
  if coalesce(length(trim(p_motivo)),0) < 3 then raise exception 'MOTIVO_OBLIGATORIO'; end if;
  select * into s from ec_solicitudes where id = p_id for update;
  if not found then raise exception 'NO_ENCONTRADA'; end if;
  if s.estado <> 'aprobada' then raise exception 'SOLO_APROBADAS'; end if;
  if s.tipo in ('dia','medio') and s.fecha <= current_date then raise exception 'DIA_YA_PASO'; end if;
  txt := case s.tipo when 'dia' then 'Día completo ' || to_char(s.fecha,'DD/MM/YYYY')
                     when 'medio' then 'Medio día ' || to_char(s.fecha,'DD/MM/YYYY')
                     else 'Canje en dinero de ' || s.costo || ' e-coins' end;
  for mv in select * from ec_movimientos where solicitud_id = p_id loop
    insert into ec_anulaciones(movimiento, motivo, anulado_por) values (to_jsonb(mv), 'Aprobación deshecha: ' || trim(p_motivo), a.id);
  end loop;
  delete from ec_movimientos where solicitud_id = p_id;
  update ec_solicitudes set estado = 'revertida', resuelto_por = a.id, resuelto_at = now(), motivo = trim(p_motivo) where id = p_id;
  perform ec__notificar(s.persona_id, 'Se deshizo la aprobación · +' || s.costo || ' e-coins devueltos',
    txt || ' quedó sin efecto. Motivo: ' || trim(p_motivo) || '. Puedes volver a pedirlo cuando quieras.');
  return jsonb_build_object('saldo', ec__saldo(s.persona_id));
end $function$;
revoke all on function ec_admin_revertir(text, bigint, text) from public;
grant execute on function ec_admin_revertir(text, bigint, text) to anon, authenticated;

-- Historial: incluir la solicitud de cada canje para poder deshacerla desde ahí
create or replace function ec_admin_historial(p_token text, p_persona uuid default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare a ec_personas;
begin
  a := ec__admin(p_token);
  return coalesce((select jsonb_agg(x order by x.created_at desc) from (
    select mv.id, mv.tipo, mv.concepto, c.nombre as concepto_nombre, mv.cantidad, mv.mes_logro, mv.sustento, mv.created_at,
           pe.nombre, pe.proceso, cr.nombre as creado_por, mv.solicitud_id, so.fecha as solicitud_fecha
      from ec_movimientos mv join ec_personas pe on pe.id = mv.persona_id
      left join ec_conceptos c on c.id = mv.concepto left join ec_personas cr on cr.id = mv.creado_por
      left join ec_solicitudes so on so.id = mv.solicitud_id
     where p_persona is null or mv.persona_id = p_persona
     order by mv.created_at desc limit 300) x), '[]'::jsonb);
end $function$;

-- Resumen: las "resueltas recientemente" también muestran las deshechas
do $$ begin
  execute replace(pg_get_functiondef('ec_admin_resumen'::regproc),
    $q$where s.estado in ('aprobada','rechazada')$q$, $q$where s.estado in ('aprobada','rechazada','revertida')$q$);
end $$;
notify pgrst, 'reload schema';
