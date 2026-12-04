-- Imágenes adjuntas al responder solicitudes (pegar con Ctrl+V o cargar desde el PC)
create table if not exists ec_adjuntos (
  id bigint generated always as identity primary key,
  solicitud_id bigint not null references ec_solicitudes(id) on delete cascade,
  data text not null,
  creado_por uuid references ec_personas(id),
  created_at timestamptz not null default now()
);
create index if not exists ec_adjuntos_sol on ec_adjuntos(solicitud_id);
alter table ec_adjuntos enable row level security;
revoke all on ec_adjuntos from anon, authenticated;

drop function if exists ec_admin_resolver(text, bigint, boolean, text);
create function ec_admin_resolver(p_token text, p_id bigint, p_aprobar boolean, p_motivo text default null, p_adjuntos jsonb default null)
returns void language plpgsql security definer set search_path to 'public' as $function$
declare a ec_personas; s ec_solicitudes; txt text; img jsonb; n int := 0; v_data text;
begin
  a := ec__admin(p_token);
  select * into s from ec_solicitudes where id = p_id and estado = 'pendiente' for update;
  if not found then raise exception 'NO_ENCONTRADA'; end if;
  if p_adjuntos is not null and jsonb_typeof(p_adjuntos) = 'array' then
    if jsonb_array_length(p_adjuntos) > 3 then raise exception 'MAX_3_IMAGENES'; end if;
    for img in select value from jsonb_array_elements(p_adjuntos) loop
      v_data := img #>> '{}';
      if v_data !~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/=]+$' then raise exception 'IMAGEN_INVALIDA'; end if;
      if length(v_data) > 2000000 then raise exception 'IMAGEN_MUY_GRANDE'; end if;
      insert into ec_adjuntos(solicitud_id, data, creado_por) values (p_id, v_data, a.id);
      n := n + 1;
    end loop;
  end if;
  txt := case s.tipo when 'dia' then 'Día completo ' || to_char(s.fecha,'DD/MM/YYYY')
                     when 'medio' then 'Medio día ' || to_char(s.fecha,'DD/MM/YYYY')
                     else 'Canje en dinero de ' || s.costo || ' e-coins' end;
  if p_aprobar then
    if ec__saldo(s.persona_id) < s.costo then raise exception 'SALDO_INSUFICIENTE'; end if;
    update ec_solicitudes set estado = 'aprobada', resuelto_por = a.id, resuelto_at = now(), motivo = nullif(trim(coalesce(p_motivo,'')),'') where id = p_id;
    insert into ec_movimientos(persona_id, tipo, cantidad, sustento, solicitud_id, creado_por)
    values (s.persona_id, case when s.tipo = 'dinero' then 'canje_dinero' else 'canje_tiempo' end, -s.costo, txt, s.id, a.id);
    perform ec__notificar(s.persona_id, case when s.tipo = 'dinero' then '¡Canje aprobado!' else '¡Tu tiempo libre fue aprobado!' end, txt || ' · −' || s.costo || ' e-coins');
  else
    if coalesce(length(trim(p_motivo)),0) < 3 then raise exception 'MOTIVO_OBLIGATORIO'; end if;
    update ec_solicitudes set estado = 'rechazada', resuelto_por = a.id, resuelto_at = now(), motivo = trim(p_motivo) where id = p_id;
    perform ec__notificar(s.persona_id, 'Solicitud no aprobada', txt || ' · Motivo: ' || trim(p_motivo) || '. Conservas tus e-coins.'
      || case when n > 0 then ' Hay ' || n || case when n = 1 then ' imagen adjunta' else ' imágenes adjuntas' end || ' en Mis solicitudes.' else '' end);
  end if;
end $function$;

create or replace function ec_solicitud_adjuntos(p_token text, p_id bigint)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare p ec_personas; s record;
begin
  p := ec__sesion(p_token);
  select so.persona_id, pe.proceso into s from ec_solicitudes so join ec_personas pe on pe.id = so.persona_id where so.id = p_id;
  if not found then raise exception 'NO_ENCONTRADA'; end if;
  if not (s.persona_id = p.id or p.rol = 'admin' or ((p.rol = 'lider' or p.es_lider) and p.proceso = s.proceso)) then raise exception 'NO_AUTORIZADO'; end if;
  return coalesce((select jsonb_agg(data order by id) from ec_adjuntos where solicitud_id = p_id), '[]'::jsonb);
end $function$;

-- ec_yo: cada solicitud trae cuántas imágenes tiene
create or replace function ec_yo(p_token text)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare p ec_personas; anio int := extract(year from current_date);
begin
  p := ec__sesion(p_token);
  return jsonb_build_object(
    'persona', jsonb_build_object('id', p.id, 'nombre', p.nombre, 'documento', p.documento, 'proceso', p.proceso, 'rol', p.rol, 'es_lider', (p.es_lider or p.rol = 'lider'), 'debe_cambiar_pin', p.debe_cambiar_pin),
    'saldo', ec__saldo(p.id),
    'comprometido', ec__comprometido(p.id),
    'dias_tomados', (select coalesce(sum(case tipo when 'dia' then 1 when 'medio' then 0.5 else 0 end),0) from ec_solicitudes
                      where persona_id = p.id and estado = 'aprobada' and extract(year from fecha) = anio),
    'ganados_anio', (select coalesce(sum(cantidad),0) from ec_movimientos where persona_id = p.id and tipo = 'ganancia' and extract(year from created_at) = anio),
    'proximo_vence', (select min(vence) from ec_movimientos where persona_id = p.id and tipo = 'ganancia' and vence >= current_date),
    'movimientos', coalesce((select jsonb_agg(m order by m.created_at desc) from (
        select mv.id, mv.tipo, mv.concepto, c.nombre as concepto_nombre, mv.cantidad, mv.mes_logro, mv.sustento, mv.created_at, mv.vence
          from ec_movimientos mv left join ec_conceptos c on c.id = mv.concepto
         where mv.persona_id = p.id order by mv.created_at desc limit 60) m), '[]'::jsonb),
    'solicitudes', coalesce((select jsonb_agg(s order by s.created_at desc) from (
        select so.id, so.tipo, so.fecha, so.costo, so.estado, so.visto_bueno_lider, so.motivo, so.created_at, so.resuelto_at,
               (select count(*) from ec_adjuntos ad where ad.solicitud_id = so.id) as adjuntos
          from ec_solicitudes so where so.persona_id = p.id order by so.created_at desc limit 40) s), '[]'::jsonb),
    'notificaciones', coalesce((select jsonb_agg(n order by n.created_at desc) from (
        select id, titulo, cuerpo, leida, created_at from ec_notificaciones where persona_id = p.id order by created_at desc limit 40) n), '[]'::jsonb),
    'config', (select jsonb_object_agg(clave, valor) from ec_config),
    'conceptos', (select jsonb_agg(c order by c.orden) from ec_conceptos c where activo)
  );
end $function$;

revoke all on function ec_admin_resolver(text, bigint, boolean, text, jsonb) from public;
grant execute on function ec_admin_resolver(text, bigint, boolean, text, jsonb) to anon, authenticated;
revoke all on function ec_solicitud_adjuntos(text, bigint) from public;
grant execute on function ec_solicitud_adjuntos(text, bigint) to anon, authenticated;
notify pgrst, 'reload schema';
