-- 04 · Imagen adjunta al rechazar una solicitud (día, medio día o dinero)
-- Gerencia puede adjuntar UNA imagen (pegada con Ctrl+V o cargada desde el PC) junto al motivo del rechazo.
-- La imagen llega ya comprimida desde el navegador (JPEG, máx. 1600 px) como data URL y se guarda en la
-- misma solicitud. No se usa Storage: así se mantiene el modelo de "todo pasa por funciones security definer".

alter table public.ec_solicitudes add column if not exists imagen_rechazo text;

-- Rechaza con motivo y, opcionalmente, imagen. Reutiliza ec_admin_resolver tal como está en la base
-- (valida admin, estado pendiente, motivo y envía el aviso), y en la misma transacción guarda la imagen.
create or replace function public.ec_admin_rechazar(p_token text, p_id bigint, p_motivo text, p_imagen text default null)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_img text := nullif(trim(coalesce(p_imagen, '')), '');
  v_persona uuid;
begin
  if v_img is not null then
    if length(v_img) > 3000000 then raise exception 'IMAGEN_MUY_GRANDE'; end if;
    if v_img !~ '^data:image/(jpeg|png|webp|gif);base64,[A-Za-z0-9+/=]+$' then raise exception 'IMAGEN_INVALIDA'; end if;
  end if;

  perform ec_admin_resolver(p_token, p_id, false, p_motivo);

  if v_img is not null then
    update ec_solicitudes set imagen_rechazo = v_img where id = p_id returning persona_id into v_persona;
    -- now() es el mismo en toda la transacción: toca solo el aviso que acaba de crear ec_admin_resolver
    update ec_notificaciones
       set cuerpo = coalesce(cuerpo, '') || ' Gerencia adjuntó una imagen: mírala en Mis solicitudes.'
     where persona_id = v_persona and created_at = now();
  end if;
end $$;

-- Devuelve la imagen de una solicitud: la ve su dueño o un administrador.
create or replace function public.ec_solicitud_imagen(p_token text, p_id bigint)
returns text
language plpgsql security definer set search_path = public as $$
declare v_yo ec_personas; v_s ec_solicitudes;
begin
  v_yo := ec__sesion(p_token);
  select * into v_s from ec_solicitudes where id = p_id;
  if not found then raise exception 'NO_ENCONTRADA'; end if;
  if v_s.persona_id <> v_yo.id and v_yo.rol <> 'admin' then raise exception 'NO_AUTORIZADO'; end if;
  return v_s.imagen_rechazo;
end $$;

-- Ids de solicitudes con imagen que la persona puede ver (las suyas; un admin, todas).
-- Solo ids, para no cargar las imágenes en ec_yo ni en ec_admin_resumen.
create or replace function public.ec_solicitudes_con_imagen(p_token text)
returns bigint[]
language plpgsql security definer set search_path = public as $$
declare v_yo ec_personas;
begin
  v_yo := ec__sesion(p_token);
  return coalesce((select array_agg(id) from ec_solicitudes
                    where imagen_rechazo is not null and (persona_id = v_yo.id or v_yo.rol = 'admin')), '{}');
end $$;

revoke all on function public.ec_admin_rechazar(text, bigint, text, text) from public, anon, authenticated;
revoke all on function public.ec_solicitud_imagen(text, bigint) from public, anon, authenticated;
revoke all on function public.ec_solicitudes_con_imagen(text) from public, anon, authenticated;
grant execute on function public.ec_admin_rechazar(text, bigint, text, text) to anon, authenticated;
grant execute on function public.ec_solicitud_imagen(text, bigint) to anon, authenticated;
grant execute on function public.ec_solicitudes_con_imagen(text) to anon, authenticated;

notify pgrst, 'reload schema';
