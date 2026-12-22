-- Anular movimientos registrados por error (desde el Historial del panel)
create table if not exists ec_anulaciones (
  id bigint generated always as identity primary key,
  movimiento jsonb not null,
  motivo text,
  anulado_por uuid references ec_personas(id),
  created_at timestamptz not null default now()
);
alter table ec_anulaciones enable row level security;
revoke all on ec_anulaciones from anon, authenticated;

create or replace function ec_admin_movimiento_anular(p_token text, p_id bigint, p_motivo text default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare a ec_personas; mv ec_movimientos; v_nombre text;
begin
  a := ec__admin(p_token);
  select * into mv from ec_movimientos where id = p_id for update;
  if not found then raise exception 'NO_ENCONTRADA'; end if;
  if mv.tipo not in ('ganancia','ajuste') then raise exception 'MOV_NO_ANULABLE'; end if;
  if ec__saldo(mv.persona_id) - mv.cantidad < 0 then raise exception 'SALDO_NEGATIVO'; end if;
  select coalesce(c.nombre, 'Corrección') into v_nombre from (select 1) x left join ec_conceptos c on c.id = mv.concepto;
  insert into ec_anulaciones(movimiento, motivo, anulado_por) values (to_jsonb(mv), nullif(trim(coalesce(p_motivo,'')),''), a.id);
  delete from ec_movimientos where id = p_id;
  perform ec__notificar(mv.persona_id, 'Registro anulado: ' || case when mv.cantidad > 0 then '−' else '+' end || abs(mv.cantidad) || ' e-coins',
    v_nombre || coalesce(' · ' || to_char(mv.mes_logro, 'MM/YYYY'), '') || ' fue anulado porque se registró por error.'
    || coalesce(' Motivo: ' || nullif(trim(coalesce(p_motivo,'')),'') || '.', ''));
  return jsonb_build_object('saldo', ec__saldo(mv.persona_id));
end $function$;

revoke all on function ec_admin_movimiento_anular(text, bigint, text) from public;
grant execute on function ec_admin_movimiento_anular(text, bigint, text) to anon, authenticated;
notify pgrst, 'reload schema';
