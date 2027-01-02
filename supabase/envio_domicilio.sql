-- Domicilio con valor fijo (2 ene 2027, pedido de Richi): $10.000 en Bogotá.
-- crear_pedido guarda envio = 10000 cuando la entrega es a domicilio y total = subtotal + envio,
-- así Wompi cobra productos + domicilio. Recoger en el local sigue sin costo.
-- Si cambia el valor, cambiarlo aquí y en ENVIO de index.html.

create or replace function crear_pedido(cliente jsonb, items jsonb, metodo text default 'contraentrega')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  it jsonb; p record; n int; lineas jsonb := '[]'::jsonb; sub int := 0; env int := 0; ped public.pedidos;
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

  -- Domicilio en Bogotá: valor fijo de $10.000 (recoger en el local es gratis)
  if ent = 'domicilio' then env := 10000; end if;

  insert into public.pedidos (estado_pago, metodo_pago, cliente_nombre, cliente_doc, cliente_tel, cliente_email,
      entrega, direccion, barrio, localidad, notas_cliente, items, subtotal, envio, total)
  values (case when metodo = 'contraentrega' then 'contraentrega' else 'pendiente' end, metodo,
      left(trim(cliente->>'nombre'),120), left(cliente->>'doc',30), left(cliente->>'tel',30), left(cliente->>'email',120),
      ent, left(cliente->>'direccion',200), left(cliente->>'barrio',80), left(cliente->>'localidad',60), left(cliente->>'notas',500),
      lineas, sub, env, sub + env)
  returning * into ped;

  return jsonb_build_object('numero', ped.numero, 'total', ped.total, 'estado_pago', ped.estado_pago);
end $$;
revoke all on function crear_pedido(jsonb, jsonb, text) from public;
grant execute on function crear_pedido(jsonb, jsonb, text) to anon, authenticated;
