-- Servitecnicos: inventario automático (1 ene 2027)
-- Pegar en Supabase > SQL Editor > New query > Run. Se puede correr más de una vez sin problema.
--
-- Qué hace:
--   * Cada venta descuenta sola las unidades de la tabla productos:
--       - Contra entrega: apenas el cliente hace el pedido.
--       - Pago en línea (Wompi): cuando el pago queda "pagado" (si el pago falla, no se toca nada).
--   * Si el dueño marca el pedido "Cancelado" en /pedidos, las unidades vuelven al inventario.
--     Si lo reactiva, se descuentan otra vez.
--   * Los pedidos de prueba (prueba = true) no tocan el inventario.
--   * La tienda ya no deja pedir más unidades de las que quedan.
--   * Los pedidos que ya existían antes de este cambio quedan marcados como "ya descontados",
--     para no restar otra vez ventas viejas.

-- 1. Marca por pedido: ¿ya se restaron sus unidades?
--    (se crea con "true" para que los pedidos viejos no descuenten; los nuevos empiezan en false)
alter table pedidos add column if not exists inventario_descontado boolean not null default true;
alter table pedidos alter column inventario_descontado set default false;

-- 2. Resta (o devuelve) las unidades de un pedido
create or replace function pedidos_mover_inventario(lineas jsonb, signo int) returns void
language plpgsql security definer set search_path = '' as $$
declare it jsonb;
begin
  for it in select * from jsonb_array_elements(coalesce(lineas, '[]'::jsonb)) loop
    update public.productos
       set cantidad = greatest(0, cantidad + signo * greatest(0, coalesce((it->>'cantidad')::int, 0)))
     where codigo = it->>'codigo';
  end loop;
end $$;
revoke all on function pedidos_mover_inventario(jsonb, int) from public, anon, authenticated;

-- 3. Se ejecuta solo cada vez que se crea o cambia un pedido
create or replace function pedidos_inventario() returns trigger
language plpgsql security definer set search_path = '' as $$
declare debe boolean;
begin
  debe := not new.prueba
          and new.estado <> 'cancelado'
          and new.estado_pago in ('pagado', 'contraentrega');
  if debe and not new.inventario_descontado then
    perform public.pedidos_mover_inventario(new.items, -1);
    new.inventario_descontado := true;
  elsif not debe and new.inventario_descontado and tg_op = 'UPDATE' then
    -- Cancelado (o marcado de prueba): devolver lo que se había restado
    perform public.pedidos_mover_inventario(old.items, 1);
    new.inventario_descontado := false;
  elsif not debe and tg_op = 'INSERT' then
    new.inventario_descontado := false;
  end if;
  return new;
end $$;
revoke all on function pedidos_inventario() from public, anon, authenticated;

drop trigger if exists pedidos_inventario on pedidos;
create trigger pedidos_inventario before insert or update on pedidos
  for each row execute function pedidos_inventario();

-- 4. crear_pedido: igual que antes, pero no acepta más unidades de las que quedan
create or replace function crear_pedido(cliente jsonb, items jsonb, metodo text default 'contraentrega')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  it jsonb; p record; n int; lineas jsonb := '[]'::jsonb; sub int := 0; ped public.pedidos;
  ent text := coalesce(nullif(cliente->>'entrega',''),'domicilio');
begin
  if jsonb_typeof(items) <> 'array' or jsonb_array_length(items) = 0 or jsonb_array_length(items) > 50 then
    raise exception 'El pedido no tiene productos';
  end if;
  if coalesce(trim(cliente->>'nombre'),'') = '' or length(regexp_replace(coalesce(cliente->>'tel',''),'\D','','g')) < 10 then
    raise exception 'Faltan el nombre o el celular';
  end if;
  if ent = 'domicilio' and coalesce(trim(cliente->>'direccion'),'') = '' then
    raise exception 'Falta la dirección de envío';
  end if;
  if metodo not in ('tarjeta','pse','nequi','wompi','contraentrega') then metodo := 'wompi'; end if;

  for it in select * from jsonb_array_elements(items) loop
    n := greatest(1, least(99, coalesce((it->>'cantidad')::int, 1)));
    select codigo, nombre, cantidad, case when precio_oferta is not null and precio_oferta < precio then precio_oferta else precio end as valor
      into p from public.productos where codigo = it->>'codigo' and visible;
    if not found or p.valor is null or p.valor <= 0 then
      raise exception 'Producto no disponible: %', it->>'codigo';
    end if;
    if p.cantidad < n then
      if p.cantidad <= 0 then
        raise exception 'Producto no disponible: % (agotado)', p.nombre;
      end if;
      raise exception 'Producto no disponible: solo quedan % unidades de %', p.cantidad, p.nombre;
    end if;
    lineas := lineas || jsonb_build_object('codigo', p.codigo, 'nombre', p.nombre, 'cantidad', n, 'precio', p.valor);
    sub := sub + p.valor * n;
  end loop;

  insert into public.pedidos (estado_pago, metodo_pago, cliente_nombre, cliente_doc, cliente_tel, cliente_email,
      entrega, direccion, barrio, localidad, notas_cliente, items, subtotal, envio, total)
  values (case when metodo = 'contraentrega' then 'contraentrega' else 'pendiente' end, metodo,
      left(trim(cliente->>'nombre'),120), left(cliente->>'doc',30), left(cliente->>'tel',30), left(cliente->>'email',120),
      ent, left(cliente->>'direccion',200), left(cliente->>'barrio',80), left(cliente->>'localidad',60), left(cliente->>'notas',500),
      lineas, sub, 0, sub)
  returning * into ped;

  return jsonb_build_object('numero', ped.numero, 'total', ped.total, 'estado_pago', ped.estado_pago);
end $$;
revoke all on function crear_pedido(jsonb, jsonb, text) from public;
grant execute on function crear_pedido(jsonb, jsonb, text) to anon, authenticated;
