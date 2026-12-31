create table if not exists equia_backups(user_id uuid primary key references auth.users on delete cascade, payload jsonb not null, updated_at timestamptz not null);
alter table equia_backups enable row level security;
drop policy if exists propio on equia_backups;
create policy propio on equia_backups for all using (auth.uid()=user_id) with check (auth.uid()=user_id);
create table if not exists equia_resenas(user_id uuid primary key references auth.users on delete cascade, estrellas int check (estrellas between 1 and 5), texto text, alias_publico text, autoriza_publicar boolean default false, creada_en timestamptz default now(), actualizada_en timestamptz default now());
alter table equia_resenas enable row level security;
drop policy if exists propia on equia_resenas;
create policy propia on equia_resenas for all using (auth.uid()=user_id) with check (auth.uid()=user_id);
drop policy if exists publicas on equia_resenas;
create policy publicas on equia_resenas for select using (autoriza_publicar);
grant select,insert,update,delete on equia_backups to authenticated;
grant select on equia_resenas to anon,authenticated;
grant insert,update,delete on equia_resenas to authenticated;
notify pgrst,'reload schema';

-- Chat del equipo en tiempo real: sala por código, solo integrantes leen/escriben.
create table if not exists equia_chat_miembros(sala text not null check (char_length(sala) between 4 and 40), user_id uuid not null references auth.users on delete cascade, nombre text not null default '' check (char_length(nombre) <= 120), creada_en timestamptz not null default now(), actualizada_en timestamptz not null default now(), primary key (sala, user_id));
alter table equia_chat_miembros enable row level security;
drop policy if exists propia on equia_chat_miembros;
create policy propia on equia_chat_miembros for all using (auth.uid()=user_id) with check (auth.uid()=user_id);
create table if not exists equia_mensajes(id uuid primary key default gen_random_uuid(), sala text not null check (char_length(sala) between 4 and 40), user_id uuid not null references auth.users on delete cascade, autor text not null default '', texto text not null check (char_length(texto) between 1 and 1000), creada_en timestamptz not null default now());
create index if not exists equia_mensajes_sala_fecha on equia_mensajes (sala, creada_en desc);
alter table equia_mensajes replica identity full;
alter table equia_mensajes enable row level security;
drop policy if exists leer_sala on equia_mensajes;
create policy leer_sala on equia_mensajes for select using (exists (select 1 from equia_chat_miembros m where m.sala=equia_mensajes.sala and m.user_id=auth.uid()));
drop policy if exists escribir_sala on equia_mensajes;
create policy escribir_sala on equia_mensajes for insert with check (auth.uid()=user_id and exists (select 1 from equia_chat_miembros m where m.sala=equia_mensajes.sala and m.user_id=auth.uid()));
drop policy if exists borrar_propio on equia_mensajes;
create policy borrar_propio on equia_mensajes for delete using (auth.uid()=user_id);
grant select,insert,delete on equia_chat_miembros to authenticated;
grant select,insert,delete on equia_mensajes to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='equia_mensajes') then
    alter publication supabase_realtime add table public.equia_mensajes;
  end if;
end $$;
notify pgrst,'reload schema';

-- Tableros compartidos en tiempo real: misma sala por código del chat.
-- Solo las integrantes de la sala (equia_chat_miembros) leen, crean, editan y borran.
create table if not exists equia_tableros_compartidos(sala text not null check (char_length(sala) between 4 and 40), id text not null, nombre text not null check (char_length(nombre) between 1 and 120), tareas jsonb not null default '[]'::jsonb, creado_por uuid references auth.users on delete set null, actualizada_por uuid references auth.users on delete set null, creada_en timestamptz not null default now(), actualizada_en timestamptz not null default now(), primary key (sala, id));
create index if not exists equia_tableros_compartidos_sala on equia_tableros_compartidos (sala, creada_en);
alter table equia_tableros_compartidos replica identity full;
alter table equia_tableros_compartidos enable row level security;
drop policy if exists leer_sala on equia_tableros_compartidos;
create policy leer_sala on equia_tableros_compartidos for select using (exists (select 1 from equia_chat_miembros m where m.sala=equia_tableros_compartidos.sala and m.user_id=auth.uid()));
drop policy if exists crear_sala on equia_tableros_compartidos;
create policy crear_sala on equia_tableros_compartidos for insert with check (creado_por=auth.uid() and actualizada_por=auth.uid() and exists (select 1 from equia_chat_miembros m where m.sala=equia_tableros_compartidos.sala and m.user_id=auth.uid()));
drop policy if exists editar_sala on equia_tableros_compartidos;
create policy editar_sala on equia_tableros_compartidos for update using (exists (select 1 from equia_chat_miembros m where m.sala=equia_tableros_compartidos.sala and m.user_id=auth.uid())) with check (actualizada_por=auth.uid() and exists (select 1 from equia_chat_miembros m where m.sala=equia_tableros_compartidos.sala and m.user_id=auth.uid()));
drop policy if exists borrar_sala on equia_tableros_compartidos;
create policy borrar_sala on equia_tableros_compartidos for delete using (exists (select 1 from equia_chat_miembros m where m.sala=equia_tableros_compartidos.sala and m.user_id=auth.uid()));
grant select,insert,update,delete on equia_tableros_compartidos to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='equia_tableros_compartidos') then
    alter publication supabase_realtime add table public.equia_tableros_compartidos;
  end if;
end $$;
notify pgrst,'reload schema';

-- Drive del equipo: bucket privado + metadatos, misma sala por código.
-- Solo las integrantes de la sala (equia_chat_miembros) leen, suben y descargan.
-- Cada archivo vive en la ruta <sala>/<id>.<extension>; máximo 25 MB.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('equia-documentos', 'equia-documentos', false, 26214400, null)
on conflict (id) do update set public = false, file_size_limit = 26214400, allowed_mime_types = null;

create table if not exists equia_documentos(
  id uuid primary key,
  sala text not null check (char_length(sala) between 4 and 40),
  user_id uuid not null references auth.users on delete cascade,
  autor text not null default '',
  nombre text not null check (char_length(nombre) between 1 and 180),
  ruta text not null unique check (ruta like sala || '/%'),
  tipo text not null default 'application/octet-stream',
  tamano bigint not null check (tamano > 0 and tamano <= 26214400),
  creada_en timestamptz not null default now(),
  check (nombre ~* '\.(pdf|zip|doc|docx|xls|xlsx|ppt|pptx|txt|csv|md|jpg|jpeg|png|webp)$')
);
create index if not exists equia_documentos_sala_fecha on equia_documentos (sala, creada_en desc);
alter table equia_documentos replica identity full;
alter table equia_documentos enable row level security;
drop policy if exists leer_sala on equia_documentos;
create policy leer_sala on equia_documentos for select using (
  exists (select 1 from equia_chat_miembros m
          where m.sala = equia_documentos.sala and m.user_id = auth.uid()));
drop policy if exists subir_sala on equia_documentos;
create policy subir_sala on equia_documentos for insert with check (
  user_id = auth.uid()
  and exists (select 1 from equia_chat_miembros m
              where m.sala = equia_documentos.sala and m.user_id = auth.uid()));
drop policy if exists borrar_propio on equia_documentos;
create policy borrar_propio on equia_documentos for delete using (
  user_id = auth.uid()
  and exists (select 1 from equia_chat_miembros m
              where m.sala = equia_documentos.sala and m.user_id = auth.uid()));
grant select, insert, delete on equia_documentos to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public'
                   and tablename = 'equia_documentos') then
    alter publication supabase_realtime add table public.equia_documentos;
  end if;
end $$;

-- Políticas de Storage: la primera carpeta de la ruta es el código de la sala.
drop policy if exists equia_documentos_leer on storage.objects;
create policy equia_documentos_leer on storage.objects for select to authenticated using (
  bucket_id = 'equia-documentos'
  and exists (select 1 from equia_chat_miembros m
              where m.sala = (storage.foldername(name))[1] and m.user_id = auth.uid()));
drop policy if exists equia_documentos_subir on storage.objects;
create policy equia_documentos_subir on storage.objects for insert to authenticated with check (
  bucket_id = 'equia-documentos'
  and exists (select 1 from equia_chat_miembros m
              where m.sala = (storage.foldername(name))[1] and m.user_id = auth.uid()));
drop policy if exists equia_documentos_borrar on storage.objects;
create policy equia_documentos_borrar on storage.objects for delete to authenticated using (
  bucket_id = 'equia-documentos'
  and owner = auth.uid()
  and exists (select 1 from equia_chat_miembros m
              where m.sala = (storage.foldername(name))[1] and m.user_id = auth.uid()));

notify pgrst, 'reload schema';

-- Integrantes registradas visibles en Equipo: nombre en la sala.
-- Cada integrante guarda su nombre al entrar; solo la sala puede verlo.
alter table equia_chat_miembros add column if not exists nombre text not null default '' check (char_length(nombre) <= 120);
alter table equia_chat_miembros add column if not exists actualizada_en timestamptz not null default now();
-- Rellena el nombre de quienes ya entraron (por ejemplo Melissa) desde su registro.
update equia_chat_miembros m
set nombre = left(trim(coalesce(u.raw_user_meta_data->>'nombre', '')), 120),
    actualizada_en = now()
from auth.users u
where u.id = m.user_id
  and m.nombre = ''
  and trim(coalesce(u.raw_user_meta_data->>'nombre', '')) <> '';
-- Función sin recursión de RLS para saber si quien consulta está en la sala.
create or replace function public.equia_es_miembro(p_sala text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$ select exists (select 1 from public.equia_chat_miembros m where m.sala = p_sala and m.user_id = auth.uid()) $$;
revoke all on function public.equia_es_miembro(text) from public;
grant execute on function public.equia_es_miembro(text) to authenticated;
alter table equia_chat_miembros replica identity full;
drop policy if exists propia on equia_chat_miembros;
drop policy if exists leer_sala on equia_chat_miembros;
create policy leer_sala on equia_chat_miembros for select to authenticated
  using (user_id = auth.uid() or public.equia_es_miembro(sala));
drop policy if exists entrar_sala on equia_chat_miembros;
create policy entrar_sala on equia_chat_miembros for insert to authenticated
  with check (user_id = auth.uid());
drop policy if exists actualizar_propia on equia_chat_miembros;
create policy actualizar_propia on equia_chat_miembros for update to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists salir_sala on equia_chat_miembros;
create policy salir_sala on equia_chat_miembros for delete to authenticated
  using (user_id = auth.uid());
grant select, insert, update, delete on equia_chat_miembros to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='equia_chat_miembros') then
    alter publication supabase_realtime add table public.equia_chat_miembros;
  end if;
end $$;
notify pgrst, 'reload schema';

-- Push al teléfono con la app cerrada: suscripciones + cola de eventos.
-- Los triggers encolan chat, documentos, tableros/tareas e integrantes;
-- el Worker equia-push (cron cada minuto, service_role) envía el aviso
-- a las demás integrantes de la sala según sus preferencias.
create table if not exists equia_push_subs(
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users on delete cascade,
  endpoint text not null unique,
  p256dh text not null,
  auth text not null,
  nombre text not null default '',
  chat boolean not null default true,
  equipo boolean not null default true,
  documentos boolean not null default true,
  fechas boolean not null default true,
  tz text not null default 'America/Mexico_City',
  creada_en timestamptz not null default now(),
  actualizada_en timestamptz not null default now());
create index if not exists equia_push_subs_user on equia_push_subs (user_id);
alter table equia_push_subs enable row level security;
drop policy if exists ver_propias on equia_push_subs;
create policy ver_propias on equia_push_subs for select to authenticated using (auth.uid()=user_id);
drop policy if exists crear_propias on equia_push_subs;
create policy crear_propias on equia_push_subs for insert to authenticated with check (auth.uid()=user_id);
drop policy if exists actualizar_propias on equia_push_subs;
create policy actualizar_propias on equia_push_subs for update to authenticated using (auth.uid()=user_id) with check (auth.uid()=user_id);
drop policy if exists borrar_propias on equia_push_subs;
create policy borrar_propias on equia_push_subs for delete to authenticated using (auth.uid()=user_id);
grant select, insert, update, delete on equia_push_subs to authenticated;

create table if not exists equia_push_eventos(
  id uuid primary key default gen_random_uuid(),
  sala text not null,
  actor_id uuid,
  tipo text not null check (tipo in ('chat','equipo','documentos')),
  titulo text not null,
  cuerpo text not null,
  vista text not null default 'inicio',
  tag text,
  intentos int not null default 0,
  creada_en timestamptz not null default now(),
  procesado_en timestamptz);
create index if not exists equia_push_eventos_pendientes
  on equia_push_eventos (creada_en) where procesado_en is null;
alter table equia_push_eventos enable row level security;
-- Sin políticas ni grants: solo triggers (security definer) y el Worker.

create table if not exists equia_push_envios(
  endpoint text not null,
  tipo text not null,
  fecha_local date not null,
  enviado_en timestamptz not null default now(),
  primary key (endpoint, tipo, fecha_local));
alter table equia_push_envios enable row level security;
-- Sin políticas ni grants: solo el Worker con service_role.

create or replace function public.equia_push_encolar(
  p_sala text, p_actor uuid, p_tipo text, p_titulo text, p_cuerpo text,
  p_vista text, p_tag text)
returns void language sql security definer set search_path = public as $$
  insert into public.equia_push_eventos(sala, actor_id, tipo, titulo, cuerpo, vista, tag)
  values (p_sala, p_actor, p_tipo, left(p_titulo, 120), left(p_cuerpo, 300), p_vista, p_tag)
$$;
revoke all on function public.equia_push_encolar(text, uuid, text, text, text, text, text) from public;

create or replace function public.equia_push_chat() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.equia_push_encolar(new.sala, new.user_id, 'chat',
    'Chat del equipo · ' || coalesce(nullif(new.autor, ''), 'Una integrante'),
    new.texto, 'chat', 'equia-chat-' || new.id);
  return new;
end $$;
drop trigger if exists equia_push_chat on equia_mensajes;
create trigger equia_push_chat after insert on equia_mensajes
  for each row execute function public.equia_push_chat();

create or replace function public.equia_push_documento() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.equia_push_encolar(new.sala, new.user_id, 'documentos',
    'Documento nuevo en el Drive',
    coalesce(nullif(new.autor, ''), 'Una integrante') || ' subió ' || new.nombre,
    'documentos', 'equia-documento-' || new.id);
  return new;
end $$;
drop trigger if exists equia_push_documento on equia_documentos;
create trigger equia_push_documento after insert on equia_documentos
  for each row execute function public.equia_push_documento();

create or replace function public.equia_push_integrante() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.equia_push_encolar(new.sala, new.user_id, 'equipo',
    'Nueva integrante en tu equipo',
    coalesce(nullif(new.nombre, ''), 'Una integrante') || ' entró a tu sala de EquIA.',
    'equipo', 'equia-integrante-' || new.user_id);
  return new;
end $$;
drop trigger if exists equia_push_integrante on equia_chat_miembros;
create trigger equia_push_integrante after insert on equia_chat_miembros
  for each row execute function public.equia_push_integrante();

-- Tableros/tareas compartidas: resume qué tareas cambiaron.
create or replace function public.equia_push_tablero() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_titulo text; v_cuerpo text; v_actor uuid; v_cambios text[];
begin
  if tg_op = 'INSERT' then
    perform public.equia_push_encolar(new.sala, new.creado_por, 'equipo',
      'Nuevo tablero compartido', new.nombre, 'tableros',
      'equia-tablero-' || new.id);
    return new;
  elsif tg_op = 'DELETE' then
    perform public.equia_push_encolar(old.sala, old.actualizada_por, 'equipo',
      'Tablero compartido borrado', old.nombre, 'tableros',
      'equia-tablero-borrado-' || old.id);
    return old;
  end if;
  if new.nombre is not distinct from old.nombre
     and new.tareas is not distinct from old.tareas then
    return new;
  end if;
  select array_agg(cambio) into v_cambios from (
    select case
      when a.value is null then 'Nueva tarea: ' || (n.value->>'t')
        || case when coalesce(n.value->>'r','') <> ''
                then ' · ' || (n.value->>'r') else '' end
      when (a.value->>'e') is distinct from (n.value->>'e')
        then case when (n.value->>'e') = '3'
                  then 'Tarea hecha: ' || (n.value->>'t')
                  else '“' || (n.value->>'t') || '” cambió de estado' end
      when (a.value->>'r') is distinct from (n.value->>'r')
        then 'Responsables de “' || (n.value->>'t') || '”: '
             || coalesce(nullif(n.value->>'r',''), 'sin responsable')
      when (a.value->>'f') is distinct from (n.value->>'f')
        then 'Fecha cambiada: ' || (n.value->>'t')
      else 'Tarea editada: ' || (n.value->>'t') end as cambio
    from jsonb_array_elements(new.tareas) n
    left join jsonb_array_elements(old.tareas) a
      on a.value->>'id' = n.value->>'id'
    where a.value is null or a.value is distinct from n.value
    union all
    select 'Tarea borrada: ' || (a.value->>'t')
    from jsonb_array_elements(old.tareas) a
    where not exists (select 1 from jsonb_array_elements(new.tareas) n
                      where n.value->>'id' = a.value->>'id')
  ) cambios;
  v_titulo := new.nombre;
  v_cuerpo := case
    when new.nombre is distinct from old.nombre
      then 'Tablero renombrado: ' || new.nombre
    when v_cambios is not null
      then v_cambios[1] || case when array_length(v_cambios, 1) > 1
        then ' · y ' || (array_length(v_cambios, 1) - 1) || ' cambio(s) más'
        else '' end
    else 'Tu equipo actualizó este tablero.' end;
  perform public.equia_push_encolar(new.sala, new.actualizada_por, 'equipo',
    v_titulo, v_cuerpo, 'tableros',
    'equia-tablero-' || new.id || '-' ||
      extract(epoch from clock_timestamp())::bigint);
  return new;
end $$;
drop trigger if exists equia_push_tablero on equia_tableros_compartidos;
create trigger equia_push_tablero
  after insert or update or delete on equia_tableros_compartidos
  for each row execute function public.equia_push_tablero();

notify pgrst, 'reload schema';

-- Integrantes con nombre visible: correo de respaldo y relleno automático.
-- Si una cuenta se creó en otra app de AppIA sin nombre en su registro,
-- en Equipo se ve su correo hasta que escriba su nombre en EquIA.
alter table equia_chat_miembros add column if not exists correo text not null default '' check (char_length(correo) <= 254);
update equia_chat_miembros m
set nombre = left(trim(coalesce(nullif(u.raw_user_meta_data->>'nombre',''),
                                 nullif(u.raw_user_meta_data->>'name',''),
                                 nullif(u.raw_user_meta_data->>'full_name',''), '')), 120),
    actualizada_en = now()
from auth.users u
where u.id = m.user_id
  and m.nombre = ''
  and trim(coalesce(nullif(u.raw_user_meta_data->>'nombre',''),
                    nullif(u.raw_user_meta_data->>'name',''),
                    nullif(u.raw_user_meta_data->>'full_name',''), '')) <> '';
update equia_chat_miembros m
set correo = lower(coalesce(u.email, '')), actualizada_en = now()
from auth.users u
where u.id = m.user_id and m.correo = '' and coalesce(u.email, '') <> '';
create or replace function public.equia_miembro_rellenar() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(new.nombre, '') = '' or coalesce(new.correo, '') = '' then
    select case when coalesce(new.nombre, '') = ''
             then left(trim(coalesce(nullif(u.raw_user_meta_data->>'nombre',''),
                                     nullif(u.raw_user_meta_data->>'name',''),
                                     nullif(u.raw_user_meta_data->>'full_name',''), '')), 120)
             else new.nombre end,
           case when coalesce(new.correo, '') = ''
             then lower(coalesce(u.email, '')) else new.correo end
      into new.nombre, new.correo
      from auth.users u where u.id = new.user_id;
    new.nombre := coalesce(new.nombre, '');
    new.correo := coalesce(new.correo, '');
  end if;
  return new;
end $$;
drop trigger if exists equia_miembro_rellenar on equia_chat_miembros;
create trigger equia_miembro_rellenar
  before insert or update on equia_chat_miembros
  for each row execute function public.equia_miembro_rellenar();
notify pgrst, 'reload schema';

-- Chat: entregado y visto (palomitas) + badge de mensajes nuevos.
-- Una fila por mensaje e integrante que lo recibió: entregado_en se
-- registra cuando su dispositivo carga el mensaje y leido_en cuando
-- abre el chat. Solo las integrantes de la sala ven las lecturas.
create table if not exists equia_mensaje_lecturas(
  mensaje_id uuid not null references equia_mensajes on delete cascade,
  sala text not null check (char_length(sala) between 4 and 40),
  user_id uuid not null references auth.users on delete cascade,
  entregado_en timestamptz not null default now(),
  leido_en timestamptz,
  primary key (mensaje_id, user_id));
create index if not exists equia_mensaje_lecturas_sala
  on equia_mensaje_lecturas (sala, user_id);
alter table equia_mensaje_lecturas replica identity full;
alter table equia_mensaje_lecturas enable row level security;
drop policy if exists leer_sala on equia_mensaje_lecturas;
create policy leer_sala on equia_mensaje_lecturas for select to authenticated
  using (public.equia_es_miembro(sala));
drop policy if exists registrar_propia on equia_mensaje_lecturas;
create policy registrar_propia on equia_mensaje_lecturas for insert to authenticated
  with check (user_id = auth.uid() and public.equia_es_miembro(sala)
    and exists (select 1 from equia_mensajes m
                where m.id = mensaje_id and m.sala = sala
                  and m.user_id <> auth.uid()));
drop policy if exists actualizar_propia on equia_mensaje_lecturas;
create policy actualizar_propia on equia_mensaje_lecturas for update to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and public.equia_es_miembro(sala)
    and exists (select 1 from equia_mensajes m
                where m.id = mensaje_id and m.sala = sala
                  and m.user_id <> auth.uid()));
grant select, insert, update on equia_mensaje_lecturas to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public'
                   and tablename = 'equia_mensaje_lecturas') then
    alter publication supabase_realtime add table public.equia_mensaje_lecturas;
  end if;
end $$;
notify pgrst, 'reload schema';

-- Foto de perfil: avatar visible en el chat y en Equipo, solo en la sala.
-- La app la reduce a 256x256 JPEG y la guarda como data URL en la fila
-- de integrante; cada quien actualiza solo la suya (políticas existentes)
-- y solo las integrantes de la sala la leen. Sin foto se ven iniciales.
alter table equia_chat_miembros
  add column if not exists foto text not null default ''
  check (foto = '' or (foto like 'data:image/%' and char_length(foto) <= 200000));
notify pgrst, 'reload schema';

-- Perfil visible en Equipo: puesto, hobbies, favoritos y bio corta.
-- Solo lo que cada quien decida compartir; vacío no se muestra. Reusa las
-- políticas existentes: cada quien actualiza solo su fila y solo las
-- integrantes de la sala la leen. Realtime ya estaba activo en la tabla.
alter table equia_chat_miembros
  add column if not exists puesto text not null default ''
    check (char_length(puesto) <= 80),
  add column if not exists hobbies text not null default ''
    check (char_length(hobbies) <= 160),
  add column if not exists bebida text not null default ''
    check (char_length(bebida) <= 80),
  add column if not exists libro text not null default ''
    check (char_length(libro) <= 120),
  add column if not exists pelicula text not null default ''
    check (char_length(pelicula) <= 120),
  add column if not exists bio text not null default ''
    check (char_length(bio) <= 240);
notify pgrst, 'reload schema';

-- Productividad: uso de la app por integrante y sala.
-- Una fila por sala, usuaria y día: sesiones y minutos con EquIA
-- visible. La app suma con equia_registrar_uso (cada quien solo lo
-- suyo y solo si es integrante de la sala) y las integrantes de la
-- sala leen el uso para la calificación de productividad.
create table if not exists equia_uso_diario(
  sala text not null check (char_length(sala) between 4 and 40),
  user_id uuid not null references auth.users on delete cascade,
  fecha date not null default current_date,
  minutos int not null default 0 check (minutos between 0 and 1440),
  sesiones int not null default 0 check (sesiones >= 0),
  actualizada_en timestamptz not null default now(),
  primary key (sala, user_id, fecha));
create index if not exists equia_uso_diario_sala_fecha
  on equia_uso_diario (sala, fecha);
alter table equia_uso_diario enable row level security;
drop policy if exists leer_sala on equia_uso_diario;
create policy leer_sala on equia_uso_diario for select to authenticated
  using (public.equia_es_miembro(sala));
grant select on equia_uso_diario to authenticated;
create or replace function public.equia_registrar_uso(
  p_sala text, p_minutos int default 0, p_sesion boolean default false)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.equia_es_miembro(p_sala) then
    raise exception 'No eres integrante de esta sala';
  end if;
  insert into equia_uso_diario (sala, user_id, fecha, minutos, sesiones)
  values (p_sala, auth.uid(), current_date,
          least(1440, greatest(0, coalesce(p_minutos, 0))),
          case when p_sesion then 1 else 0 end)
  on conflict (sala, user_id, fecha) do update
    set minutos = least(1440, equia_uso_diario.minutos
                        + greatest(0, coalesce(p_minutos, 0))),
        sesiones = equia_uso_diario.sesiones
                   + case when p_sesion then 1 else 0 end,
        actualizada_en = now();
end $$;
revoke all on function public.equia_registrar_uso(text, int, boolean) from public;
grant execute on function public.equia_registrar_uso(text, int, boolean) to authenticated;
notify pgrst, 'reload schema';

-- Comentarios en tareas de tableros compartidos: misma sala del chat.
-- Solo las integrantes de la sala leen y comentan; cada quien borra
-- solo los suyos. Los comentarios de tableros personales viven en el
-- respaldo de cada cuenta (tarea.comentarios) y no pasan por aquí.
-- Requiere equia_es_miembro y equia_push_encolar (secciones anteriores).
create table if not exists equia_tarea_comentarios(
  id uuid primary key default gen_random_uuid(),
  sala text not null check (char_length(sala) between 4 and 40),
  tablero_id text not null check (char_length(tablero_id) between 1 and 80),
  tarea_id text not null check (char_length(tarea_id) between 1 and 80),
  user_id uuid not null references auth.users on delete cascade,
  autor text not null default '' check (char_length(autor) <= 120),
  texto text not null check (char_length(texto) between 1 and 1000),
  creada_en timestamptz not null default now());
create index if not exists equia_tarea_comentarios_sala_tarea
  on equia_tarea_comentarios (sala, tablero_id, tarea_id, creada_en);
alter table equia_tarea_comentarios replica identity full;
alter table equia_tarea_comentarios enable row level security;
drop policy if exists leer_sala on equia_tarea_comentarios;
create policy leer_sala on equia_tarea_comentarios for select to authenticated
  using (public.equia_es_miembro(sala));
drop policy if exists comentar_sala on equia_tarea_comentarios;
create policy comentar_sala on equia_tarea_comentarios for insert to authenticated
  with check (user_id = auth.uid() and public.equia_es_miembro(sala));
drop policy if exists borrar_propio on equia_tarea_comentarios;
create policy borrar_propio on equia_tarea_comentarios for delete to authenticated
  using (user_id = auth.uid());
grant select, insert, delete on equia_tarea_comentarios to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public'
                   and tablename = 'equia_tarea_comentarios') then
    alter publication supabase_realtime add table public.equia_tarea_comentarios;
  end if;
end $$;

-- Aviso push al equipo cuando alguien comenta una tarea compartida
-- (tipo equipo, misma preferencia que tableros/tareas).
create or replace function public.equia_push_comentario() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.equia_push_encolar(new.sala, new.user_id, 'equipo',
    'Nuevo comentario en una tarea',
    coalesce(nullif(new.autor, ''), 'Una integrante') || ': ' || new.texto,
    'tableros', 'equia-comentario-' || new.id);
  return new;
end $$;
drop trigger if exists equia_push_comentario on equia_tarea_comentarios;
create trigger equia_push_comentario after insert on equia_tarea_comentarios
  for each row execute function public.equia_push_comentario();
notify pgrst, 'reload schema';

-- Perfil visible en Equipo: cumpleaños, snacks favoritos y mascotas.
-- Solo lo que cada quien decida compartir; cumpleaños vacío va como null
-- y los textos vacíos no se muestran. Reusa las políticas existentes:
-- cada quien actualiza solo su fila y solo las integrantes de la sala la
-- leen. Realtime ya estaba activo en la tabla.
alter table equia_chat_miembros
  add column if not exists cumpleanos date,
  add column if not exists snacks text not null default ''
    check (char_length(snacks) <= 160),
  add column if not exists mascotas text not null default ''
    check (char_length(mascotas) <= 160);
notify pgrst, 'reload schema';

-- Proyectos del equipo: visibles y editables por toda la sala.
-- Cada proyecto vincula tableros compartidos (tableros = ids de
-- equia_tableros_compartidos de la misma sala); su avance y sus tareas
-- salen de esos tableros, que ya ve todo el equipo. El espacio
-- personal (tableros personales en equia_backups y notas) no pasa por
-- aquí y sigue privado: no hay migración ni copia de datos personales.
-- Requiere equia_es_miembro y equia_push_encolar (secciones anteriores).
create table if not exists equia_proyectos(
  sala text not null check (char_length(sala) between 4 and 40),
  id text not null check (char_length(id) between 1 and 80),
  nombre text not null check (char_length(nombre) between 1 and 120),
  descripcion text not null default '' check (char_length(descripcion) <= 600),
  estado text not null default 'Activo'
    check (estado in ('Activo', 'En pausa', 'Terminado')),
  prioridad text not null default 'Normal'
    check (prioridad in ('Alta', 'Normal', 'Baja')),
  fecha_inicio date,
  fecha_fin date,
  tableros jsonb not null default '[]'::jsonb
    check (jsonb_typeof(tableros) = 'array'),
  creado_por uuid references auth.users on delete set null,
  actualizada_por uuid references auth.users on delete set null,
  creada_en timestamptz not null default now(),
  actualizada_en timestamptz not null default now(),
  primary key (sala, id),
  check (fecha_inicio is null or fecha_fin is null
         or fecha_fin >= fecha_inicio));
create index if not exists equia_proyectos_sala
  on equia_proyectos (sala, creada_en);
alter table equia_proyectos replica identity full;
alter table equia_proyectos enable row level security;
drop policy if exists leer_sala on equia_proyectos;
create policy leer_sala on equia_proyectos for select to authenticated
  using (public.equia_es_miembro(sala));
drop policy if exists crear_sala on equia_proyectos;
create policy crear_sala on equia_proyectos for insert to authenticated
  with check (creado_por = auth.uid() and actualizada_por = auth.uid()
              and public.equia_es_miembro(sala));
drop policy if exists editar_sala on equia_proyectos;
create policy editar_sala on equia_proyectos for update to authenticated
  using (public.equia_es_miembro(sala))
  with check (actualizada_por = auth.uid()
              and public.equia_es_miembro(sala));
drop policy if exists borrar_sala on equia_proyectos;
create policy borrar_sala on equia_proyectos for delete to authenticated
  using (public.equia_es_miembro(sala));
grant select, insert, update, delete on equia_proyectos to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public'
                   and tablename = 'equia_proyectos') then
    alter publication supabase_realtime add table public.equia_proyectos;
  end if;
end $$;

-- Aviso push al equipo cuando se crea, edita o borra un proyecto
-- (tipo equipo, misma preferencia que tableros/tareas).
create or replace function public.equia_push_proyecto() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    perform public.equia_push_encolar(new.sala, new.creado_por, 'equipo',
      'Nuevo proyecto del equipo', new.nombre, 'proyectos',
      'equia-proyecto-' || new.id);
    return new;
  elsif tg_op = 'DELETE' then
    perform public.equia_push_encolar(old.sala, old.actualizada_por, 'equipo',
      'Proyecto borrado', old.nombre, 'proyectos',
      'equia-proyecto-borrado-' || old.id);
    return old;
  end if;
  if new.nombre is not distinct from old.nombre
     and new.descripcion is not distinct from old.descripcion
     and new.estado is not distinct from old.estado
     and new.prioridad is not distinct from old.prioridad
     and new.fecha_inicio is not distinct from old.fecha_inicio
     and new.fecha_fin is not distinct from old.fecha_fin
     and new.tableros is not distinct from old.tableros then
    return new;
  end if;
  perform public.equia_push_encolar(new.sala, new.actualizada_por, 'equipo',
    'Proyecto actualizado',
    new.nombre || ' · ' || new.estado, 'proyectos',
    'equia-proyecto-' || new.id || '-' ||
      extract(epoch from clock_timestamp())::bigint);
  return new;
end $$;
drop trigger if exists equia_push_proyecto on equia_proyectos;
create trigger equia_push_proyecto
  after insert or update or delete on equia_proyectos
  for each row execute function public.equia_push_proyecto();
notify pgrst, 'reload schema';

-- Comentarios en proyectos del equipo: misma sala del chat.
-- Solo las integrantes de la sala leen y comentan; cada quien borra
-- solo los suyos. Al borrar el proyecto se borran sus comentarios
-- (FK compuesta a equia_proyectos). Requiere equia_es_miembro y
-- equia_push_encolar (secciones anteriores).
create table if not exists equia_proyecto_comentarios(
  id uuid primary key default gen_random_uuid(),
  sala text not null check (char_length(sala) between 4 and 40),
  proyecto_id text not null check (char_length(proyecto_id) between 1 and 80),
  user_id uuid not null references auth.users on delete cascade,
  autor text not null default '' check (char_length(autor) <= 120),
  texto text not null check (char_length(texto) between 1 and 1000),
  creada_en timestamptz not null default now(),
  foreign key (sala, proyecto_id)
    references equia_proyectos (sala, id) on delete cascade);
create index if not exists equia_proyecto_comentarios_sala_proyecto
  on equia_proyecto_comentarios (sala, proyecto_id, creada_en);
alter table equia_proyecto_comentarios replica identity full;
alter table equia_proyecto_comentarios enable row level security;
drop policy if exists leer_sala on equia_proyecto_comentarios;
create policy leer_sala on equia_proyecto_comentarios for select to authenticated
  using (public.equia_es_miembro(sala));
drop policy if exists comentar_sala on equia_proyecto_comentarios;
create policy comentar_sala on equia_proyecto_comentarios for insert to authenticated
  with check (user_id = auth.uid() and public.equia_es_miembro(sala));
drop policy if exists borrar_propio on equia_proyecto_comentarios;
create policy borrar_propio on equia_proyecto_comentarios for delete to authenticated
  using (user_id = auth.uid());
grant select, insert, delete on equia_proyecto_comentarios to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public'
                   and tablename = 'equia_proyecto_comentarios') then
    alter publication supabase_realtime add table public.equia_proyecto_comentarios;
  end if;
end $$;

-- Aviso push al equipo cuando alguien comenta un proyecto
-- (tipo equipo, misma preferencia que proyectos/tareas).
create or replace function public.equia_push_proyecto_comentario() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_nombre text;
begin
  select nombre into v_nombre from public.equia_proyectos
   where sala = new.sala and id = new.proyecto_id;
  perform public.equia_push_encolar(new.sala, new.user_id, 'equipo',
    'Nuevo comentario en un proyecto',
    coalesce(v_nombre || ' · ', '')
      || coalesce(nullif(new.autor, ''), 'Una integrante')
      || ': ' || new.texto,
    'proyectos', 'equia-proyecto-comentario-' || new.id);
  return new;
end $$;
drop trigger if exists equia_push_proyecto_comentario on equia_proyecto_comentarios;
create trigger equia_push_proyecto_comentario
  after insert on equia_proyecto_comentarios
  for each row execute function public.equia_push_proyecto_comentario();
notify pgrst, 'reload schema';

-- Agenda del equipo: los eventos públicos los ve toda la sala en
-- tiempo real, con detalle. El detalle de los eventos privados NO
-- vive aquí: se guarda solo en el respaldo personal de cada cuenta
-- (db.eventosPrivados); para la sala se publica únicamente un bloque
-- "Ocupado" en equia_eventos_ocupados (sección al final), sin título,
-- descripción ni lugar. Solo quien creó un evento público lo edita o
-- lo borra. Requiere equia_es_miembro y equia_push_encolar.
create table if not exists equia_eventos(
  id uuid primary key default gen_random_uuid(),
  sala text not null check (char_length(sala) between 4 and 40),
  titulo text not null check (char_length(titulo) between 1 and 120),
  descripcion text not null default '' check (char_length(descripcion) <= 600),
  fecha date not null,
  hora_inicio time,
  hora_fin time,
  lugar text not null default '' check (char_length(lugar) <= 160),
  enlace_reunion text not null default ''
    check (char_length(enlace_reunion) <= 500),
  invitadas jsonb not null default '[]'::jsonb
    check (jsonb_typeof(invitadas) = 'array'),
  creado_por uuid not null references auth.users on delete cascade,
  autor text not null default '' check (char_length(autor) <= 120),
  actualizada_por uuid references auth.users on delete set null,
  creada_en timestamptz not null default now(),
  actualizada_en timestamptz not null default now(),
  check (hora_fin is null or (hora_inicio is not null and hora_fin > hora_inicio)));
create index if not exists equia_eventos_sala_fecha
  on equia_eventos (sala, fecha, hora_inicio);
alter table equia_eventos replica identity full;
alter table equia_eventos enable row level security;
drop policy if exists leer_sala on equia_eventos;
create policy leer_sala on equia_eventos for select to authenticated
  using (public.equia_es_miembro(sala));
drop policy if exists crear_sala on equia_eventos;
create policy crear_sala on equia_eventos for insert to authenticated
  with check (creado_por = auth.uid() and actualizada_por = auth.uid()
              and public.equia_es_miembro(sala));
drop policy if exists editar_propio on equia_eventos;
create policy editar_propio on equia_eventos for update to authenticated
  using (creado_por = auth.uid() and public.equia_es_miembro(sala))
  with check (creado_por = auth.uid() and actualizada_por = auth.uid()
              and public.equia_es_miembro(sala));
drop policy if exists borrar_propio on equia_eventos;
create policy borrar_propio on equia_eventos for delete to authenticated
  using (creado_por = auth.uid() and public.equia_es_miembro(sala));
grant select, insert, update, delete on equia_eventos to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public'
                   and tablename = 'equia_eventos') then
    alter publication supabase_realtime add table public.equia_eventos;
  end if;
end $$;

-- Aviso push al equipo cuando se crea, edita o borra un evento público
-- (tipo equipo, vista calendario). Los privados no generan aviso.
create or replace function public.equia_push_evento() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_cuando text;
begin
  if tg_op = 'DELETE' then
    perform public.equia_push_encolar(old.sala, old.actualizada_por, 'equipo',
      'Evento del equipo borrado', old.titulo, 'calendario',
      'equia-evento-borrado-' || old.id);
    return old;
  end if;
  if tg_op = 'UPDATE'
     and new.titulo is not distinct from old.titulo
     and new.descripcion is not distinct from old.descripcion
     and new.fecha is not distinct from old.fecha
     and new.hora_inicio is not distinct from old.hora_inicio
     and new.hora_fin is not distinct from old.hora_fin
     and new.lugar is not distinct from old.lugar then
    return new;
  end if;
  v_cuando := to_char(new.fecha, 'DD/MM/YYYY')
    || case when new.hora_inicio is not null
            then ' · ' || to_char(new.hora_inicio, 'HH24:MI')
                 || case when new.hora_fin is not null
                         then ' a ' || to_char(new.hora_fin, 'HH24:MI') else '' end
            else ' · Todo el día' end
    || case when coalesce(new.lugar, '') <> '' then ' · ' || new.lugar else '' end;
  perform public.equia_push_encolar(new.sala, new.actualizada_por, 'equipo',
    case when tg_op = 'INSERT' then 'Nuevo evento del equipo'
         else 'Evento actualizado' end,
    new.titulo || ' · ' || v_cuando, 'calendario',
    'equia-evento-' || new.id || '-' ||
      extract(epoch from clock_timestamp())::bigint);
  return new;
end $$;
drop trigger if exists equia_push_evento on equia_eventos;
create trigger equia_push_evento
  after insert or update or delete on equia_eventos
  for each row execute function public.equia_push_evento();
notify pgrst, 'reload schema';

-- Reporte de ventas del equipo: ventas, objetivos mensuales por app y
-- por persona, y plan de trabajo con responsables y fechas. Todo vive
-- en la sala y todo el equipo lo ve y lo edita en tiempo real. Solo las
-- ventas Pagadas cuentan para totales y objetivos (lo calcula la app).
-- Montos en pesos mexicanos. Requiere equia_es_miembro y
-- equia_push_encolar (secciones anteriores).
create table if not exists equia_ventas(
  id uuid primary key default gen_random_uuid(),
  sala text not null check (char_length(sala) between 4 and 40),
  app text not null default 'Otra' check (char_length(app) between 1 and 60),
  plan text not null default '' check (char_length(plan) <= 80),
  cliente text not null default '' check (char_length(cliente) <= 160),
  monto numeric(12,2) not null default 0 check (monto >= 0),
  cantidad int not null default 1 check (cantidad between 1 and 999),
  fecha date not null,
  persona text not null default '' check (char_length(persona) <= 120),
  canal text not null default '' check (char_length(canal) <= 80),
  estado text not null default 'Pagada'
    check (estado in ('Pagada', 'Pendiente', 'Cancelada')),
  nota text not null default '' check (char_length(nota) <= 600),
  creado_por uuid references auth.users on delete set null,
  autor text not null default '' check (char_length(autor) <= 120),
  actualizada_por uuid references auth.users on delete set null,
  creada_en timestamptz not null default now(),
  actualizada_en timestamptz not null default now());
create index if not exists equia_ventas_sala_fecha
  on equia_ventas (sala, fecha desc);
alter table equia_ventas replica identity full;
alter table equia_ventas enable row level security;
drop policy if exists leer_sala on equia_ventas;
create policy leer_sala on equia_ventas for select to authenticated
  using (public.equia_es_miembro(sala));
drop policy if exists crear_sala on equia_ventas;
create policy crear_sala on equia_ventas for insert to authenticated
  with check (creado_por = auth.uid() and actualizada_por = auth.uid()
              and public.equia_es_miembro(sala));
drop policy if exists editar_sala on equia_ventas;
create policy editar_sala on equia_ventas for update to authenticated
  using (public.equia_es_miembro(sala))
  with check (actualizada_por = auth.uid()
              and public.equia_es_miembro(sala));
drop policy if exists borrar_sala on equia_ventas;
create policy borrar_sala on equia_ventas for delete to authenticated
  using (public.equia_es_miembro(sala));
grant select, insert, update, delete on equia_ventas to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public'
                   and tablename = 'equia_ventas') then
    alter publication supabase_realtime add table public.equia_ventas;
  end if;
end $$;

create table if not exists equia_objetivos_ventas(
  id uuid primary key default gen_random_uuid(),
  sala text not null check (char_length(sala) between 4 and 40),
  mes date not null check (extract(day from mes) = 1),
  app text not null default '' check (char_length(app) <= 60),
  persona text not null default '' check (char_length(persona) <= 120),
  meta_ventas int not null default 0 check (meta_ventas between 0 and 100000),
  meta_monto numeric(14,2) not null default 0 check (meta_monto >= 0),
  creado_por uuid references auth.users on delete set null,
  actualizada_por uuid references auth.users on delete set null,
  creada_en timestamptz not null default now(),
  actualizada_en timestamptz not null default now(),
  check (meta_ventas > 0 or meta_monto > 0),
  unique (sala, mes, app, persona));
create index if not exists equia_objetivos_ventas_sala_mes
  on equia_objetivos_ventas (sala, mes desc);
alter table equia_objetivos_ventas replica identity full;
alter table equia_objetivos_ventas enable row level security;
drop policy if exists leer_sala on equia_objetivos_ventas;
create policy leer_sala on equia_objetivos_ventas for select to authenticated
  using (public.equia_es_miembro(sala));
drop policy if exists crear_sala on equia_objetivos_ventas;
create policy crear_sala on equia_objetivos_ventas for insert to authenticated
  with check (creado_por = auth.uid() and actualizada_por = auth.uid()
              and public.equia_es_miembro(sala));
drop policy if exists editar_sala on equia_objetivos_ventas;
create policy editar_sala on equia_objetivos_ventas for update to authenticated
  using (public.equia_es_miembro(sala))
  with check (actualizada_por = auth.uid()
              and public.equia_es_miembro(sala));
drop policy if exists borrar_sala on equia_objetivos_ventas;
create policy borrar_sala on equia_objetivos_ventas for delete to authenticated
  using (public.equia_es_miembro(sala));
grant select, insert, update, delete on equia_objetivos_ventas to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public'
                   and tablename = 'equia_objetivos_ventas') then
    alter publication supabase_realtime add table public.equia_objetivos_ventas;
  end if;
end $$;

create table if not exists equia_plan_trabajo(
  id uuid primary key default gen_random_uuid(),
  sala text not null check (char_length(sala) between 4 and 40),
  titulo text not null check (char_length(titulo) between 1 and 160),
  descripcion text not null default '' check (char_length(descripcion) <= 600),
  app text not null default '' check (char_length(app) <= 60),
  responsables text not null default '' check (char_length(responsables) <= 300),
  fecha_inicio date,
  fecha_limite date,
  estado text not null default 'Por hacer'
    check (estado in ('Por hacer', 'En proceso', 'Atorada', 'Hecha')),
  prioridad text not null default 'Normal'
    check (prioridad in ('Alta', 'Normal', 'Baja')),
  avance int not null default 0 check (avance between 0 and 100),
  creado_por uuid references auth.users on delete set null,
  autor text not null default '' check (char_length(autor) <= 120),
  actualizada_por uuid references auth.users on delete set null,
  creada_en timestamptz not null default now(),
  actualizada_en timestamptz not null default now(),
  check (fecha_inicio is null or fecha_limite is null
         or fecha_limite >= fecha_inicio));
create index if not exists equia_plan_trabajo_sala
  on equia_plan_trabajo (sala, estado, fecha_limite);
alter table equia_plan_trabajo replica identity full;
alter table equia_plan_trabajo enable row level security;
drop policy if exists leer_sala on equia_plan_trabajo;
create policy leer_sala on equia_plan_trabajo for select to authenticated
  using (public.equia_es_miembro(sala));
drop policy if exists crear_sala on equia_plan_trabajo;
create policy crear_sala on equia_plan_trabajo for insert to authenticated
  with check (creado_por = auth.uid() and actualizada_por = auth.uid()
              and public.equia_es_miembro(sala));
drop policy if exists editar_sala on equia_plan_trabajo;
create policy editar_sala on equia_plan_trabajo for update to authenticated
  using (public.equia_es_miembro(sala))
  with check (actualizada_por = auth.uid()
              and public.equia_es_miembro(sala));
drop policy if exists borrar_sala on equia_plan_trabajo;
create policy borrar_sala on equia_plan_trabajo for delete to authenticated
  using (public.equia_es_miembro(sala));
grant select, insert, update, delete on equia_plan_trabajo to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public'
                   and tablename = 'equia_plan_trabajo') then
    alter publication supabase_realtime add table public.equia_plan_trabajo;
  end if;
end $$;

-- Avisos push al equipo (tipo equipo, vista ventas).
create or replace function public.equia_push_venta() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    perform public.equia_push_encolar(old.sala, old.actualizada_por, 'equipo',
      'Venta borrada',
      old.app || case when old.plan <> '' then ' · ' || old.plan else '' end,
      'ventas', 'equia-venta-borrada-' || old.id);
    return old;
  end if;
  if tg_op = 'UPDATE'
     and new.app is not distinct from old.app
     and new.plan is not distinct from old.plan
     and new.cliente is not distinct from old.cliente
     and new.monto is not distinct from old.monto
     and new.cantidad is not distinct from old.cantidad
     and new.fecha is not distinct from old.fecha
     and new.persona is not distinct from old.persona
     and new.canal is not distinct from old.canal
     and new.estado is not distinct from old.estado
     and new.nota is not distinct from old.nota then
    return new;
  end if;
  perform public.equia_push_encolar(new.sala, new.actualizada_por, 'equipo',
    case when tg_op = 'INSERT' then 'Nueva venta del equipo'
         else 'Venta actualizada' end,
    new.app
      || case when new.plan <> '' then ' · ' || new.plan else '' end
      || ' · $' || trim(to_char(new.monto * new.cantidad, 'FM999,999,990.00'))
      || ' · ' || new.estado
      || case when new.persona <> '' then ' · ' || new.persona else '' end,
    'ventas',
    'equia-venta-' || new.id || '-' ||
      extract(epoch from clock_timestamp())::bigint);
  return new;
end $$;
drop trigger if exists equia_push_venta on equia_ventas;
create trigger equia_push_venta
  after insert or update or delete on equia_ventas
  for each row execute function public.equia_push_venta();

create or replace function public.equia_push_objetivo_ventas() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    perform public.equia_push_encolar(old.sala, old.actualizada_por, 'equipo',
      'Objetivo de ventas borrado',
      coalesce(nullif(old.app, ''), 'Todas las apps') || ' · '
        || coalesce(nullif(old.persona, ''), 'Todo el equipo'),
      'ventas', 'equia-objetivo-borrado-' || old.id);
    return old;
  end if;
  if tg_op = 'UPDATE'
     and new.mes is not distinct from old.mes
     and new.app is not distinct from old.app
     and new.persona is not distinct from old.persona
     and new.meta_ventas is not distinct from old.meta_ventas
     and new.meta_monto is not distinct from old.meta_monto then
    return new;
  end if;
  perform public.equia_push_encolar(new.sala, new.actualizada_por, 'equipo',
    case when tg_op = 'INSERT' then 'Nuevo objetivo de ventas'
         else 'Objetivo de ventas actualizado' end,
    coalesce(nullif(new.app, ''), 'Todas las apps') || ' · '
      || coalesce(nullif(new.persona, ''), 'Todo el equipo')
      || case when new.meta_ventas > 0
              then ' · ' || new.meta_ventas || ' ventas' else '' end
      || case when new.meta_monto > 0
              then ' · $' || trim(to_char(new.meta_monto, 'FM999,999,990.00'))
              else '' end,
    'ventas',
    'equia-objetivo-' || new.id || '-' ||
      extract(epoch from clock_timestamp())::bigint);
  return new;
end $$;
drop trigger if exists equia_push_objetivo_ventas on equia_objetivos_ventas;
create trigger equia_push_objetivo_ventas
  after insert or update or delete on equia_objetivos_ventas
  for each row execute function public.equia_push_objetivo_ventas();

create or replace function public.equia_push_plan_trabajo() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    perform public.equia_push_encolar(old.sala, old.actualizada_por, 'equipo',
      'Acción del plan borrada', old.titulo,
      'ventas', 'equia-plan-borrado-' || old.id);
    return old;
  end if;
  if tg_op = 'UPDATE'
     and new.titulo is not distinct from old.titulo
     and new.descripcion is not distinct from old.descripcion
     and new.app is not distinct from old.app
     and new.responsables is not distinct from old.responsables
     and new.fecha_inicio is not distinct from old.fecha_inicio
     and new.fecha_limite is not distinct from old.fecha_limite
     and new.estado is not distinct from old.estado
     and new.prioridad is not distinct from old.prioridad
     and new.avance is not distinct from old.avance then
    return new;
  end if;
  perform public.equia_push_encolar(new.sala, new.actualizada_por, 'equipo',
    case when tg_op = 'INSERT' then 'Nueva acción del plan de trabajo'
         else 'Plan de trabajo actualizado' end,
    new.titulo || ' · ' || new.estado
      || case when new.responsables <> ''
              then ' · ' || new.responsables else '' end
      || case when new.fecha_limite is not null
              then ' · ' || to_char(new.fecha_limite, 'DD/MM/YYYY') else '' end,
    'ventas',
    'equia-plan-' || new.id || '-' ||
      extract(epoch from clock_timestamp())::bigint);
  return new;
end $$;
drop trigger if exists equia_push_plan_trabajo on equia_plan_trabajo;
create trigger equia_push_plan_trabajo
  after insert or update or delete on equia_plan_trabajo
  for each row execute function public.equia_push_plan_trabajo();
notify pgrst, 'reload schema';


-- Espacios ocupados: bloque "Ocupado" de los eventos privados.
-- SEGURIDAD: esta tabla NO tiene columnas de título, descripción ni
-- lugar; el detalle privado nunca sale del respaldo personal de su
-- dueña (db.eventosPrivados). La sala solo ve quién está ocupada,
-- la fecha y la hora. Cada quien crea/edita/borra solo sus bloques.
-- Sin trigger push: un evento privado no genera aviso al equipo.
-- Requiere equia_es_miembro (sección del chat).
create table if not exists equia_eventos_ocupados(
  sala text not null check (char_length(sala) between 4 and 40),
  evento_id text not null check (char_length(evento_id) between 1 and 80),
  user_id uuid not null references auth.users on delete cascade,
  autor text not null default '' check (char_length(autor) <= 120),
  fecha date not null,
  hora_inicio time,
  hora_fin time,
  creada_en timestamptz not null default now(),
  actualizada_en timestamptz not null default now(),
  primary key (sala, user_id, evento_id),
  check (hora_fin is null or (hora_inicio is not null and hora_fin > hora_inicio)));
create index if not exists equia_eventos_ocupados_sala_fecha
  on equia_eventos_ocupados (sala, fecha, hora_inicio);
alter table equia_eventos_ocupados replica identity full;
alter table equia_eventos_ocupados enable row level security;
drop policy if exists leer_sala on equia_eventos_ocupados;
create policy leer_sala on equia_eventos_ocupados for select to authenticated
  using (public.equia_es_miembro(sala));
drop policy if exists crear_propio on equia_eventos_ocupados;
create policy crear_propio on equia_eventos_ocupados for insert to authenticated
  with check (user_id = auth.uid() and public.equia_es_miembro(sala));
drop policy if exists editar_propio on equia_eventos_ocupados;
create policy editar_propio on equia_eventos_ocupados for update to authenticated
  using (user_id = auth.uid() and public.equia_es_miembro(sala))
  with check (user_id = auth.uid() and public.equia_es_miembro(sala));
drop policy if exists borrar_propio on equia_eventos_ocupados;
create policy borrar_propio on equia_eventos_ocupados for delete to authenticated
  using (user_id = auth.uid() and public.equia_es_miembro(sala));
grant select, insert, update, delete on equia_eventos_ocupados to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public'
                   and tablename = 'equia_eventos_ocupados') then
    alter publication supabase_realtime add table public.equia_eventos_ocupados;
  end if;
end $$;
notify pgrst, 'reload schema';


-- Reuniones en eventos públicos: enlace de Meet/Zoom/Teams e
-- invitadas del equipo. EquIA no crea el enlace automáticamente:
-- se crea con la cuenta de cada quien (Google Calendar / Meet) y
-- se pega en la app. Los eventos privados guardan enlace e
-- invitadas solo en el respaldo personal; equia_eventos_ocupados
-- sigue sin título, descripción, lugar, enlace ni invitadas.
alter table equia_eventos
  add column if not exists enlace_reunion text not null default ''
    check (char_length(enlace_reunion) <= 500);
alter table equia_eventos
  add column if not exists invitadas jsonb not null default '[]'::jsonb
    check (jsonb_typeof(invitadas) = 'array');

-- Push de eventos con reunión: avisa también si cambia el enlace
-- o las invitadas, y dice que es reunión en línea (sin exponer el
-- enlace en la notificación).
create or replace function public.equia_push_evento() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_cuando text;
begin
  if tg_op = 'DELETE' then
    perform public.equia_push_encolar(old.sala, old.actualizada_por, 'equipo',
      'Evento del equipo borrado', old.titulo, 'calendario',
      'equia-evento-borrado-' || old.id);
    return old;
  end if;
  if tg_op = 'UPDATE'
     and new.titulo is not distinct from old.titulo
     and new.descripcion is not distinct from old.descripcion
     and new.fecha is not distinct from old.fecha
     and new.hora_inicio is not distinct from old.hora_inicio
     and new.hora_fin is not distinct from old.hora_fin
     and new.lugar is not distinct from old.lugar
     and new.enlace_reunion is not distinct from old.enlace_reunion
     and new.invitadas is not distinct from old.invitadas then
    return new;
  end if;
  v_cuando := to_char(new.fecha, 'DD/MM/YYYY')
    || case when new.hora_inicio is not null
            then ' · ' || to_char(new.hora_inicio, 'HH24:MI')
                 || case when new.hora_fin is not null
                         then ' a ' || to_char(new.hora_fin, 'HH24:MI') else '' end
            else ' · Todo el día' end
    || case when coalesce(new.lugar, '') <> '' then ' · ' || new.lugar else '' end
    || case when coalesce(new.enlace_reunion, '') <> ''
            then ' · Reunión en línea' else '' end;
  perform public.equia_push_encolar(new.sala, new.actualizada_por, 'equipo',
    case when tg_op = 'INSERT' then 'Nuevo evento del equipo'
         else 'Evento actualizado' end,
    new.titulo || ' · ' || v_cuando, 'calendario',
    'equia-evento-' || new.id || '-' ||
      extract(epoch from clock_timestamp())::bigint);
  return new;
end $$;
drop trigger if exists equia_push_evento on equia_eventos;
create trigger equia_push_evento
  after insert or update or delete on equia_eventos
  for each row execute function public.equia_push_evento();
notify pgrst, 'reload schema';


-- Videollamada dentro de EquIA + minuta de reunión.
-- video_sala: token aleatorio de la sala WebRTC de la reunión; solo
-- lo lee la sala del equipo (RLS de equia_eventos). La señalización
-- va por Supabase Realtime broadcast/presence y el audio/video
-- directo entre dispositivos: no se graba nada en EquIA.
alter table equia_eventos
  add column if not exists video_sala text not null default ''
    check (video_sala = '' or video_sala ~ '^[a-f0-9]{32,64}$');
-- Minuta: transcripción (con consentimiento) y acuerdos con
-- responsable y fecha, una por evento, visible para la sala y
-- vinculada opcionalmente a un proyecto del equipo.
create table if not exists equia_minutas(
  id uuid primary key default gen_random_uuid(),
  sala text not null check (char_length(sala) between 4 and 40),
  evento_id uuid not null references equia_eventos(id) on delete cascade,
  proyecto_id text check (proyecto_id is null or char_length(proyecto_id) between 1 and 80),
  titulo text not null default '' check (char_length(titulo) <= 120),
  transcripcion text not null default '' check (char_length(transcripcion) <= 50000),
  acuerdos jsonb not null default '[]'::jsonb
    check (jsonb_typeof(acuerdos) = 'array'),
  creado_por uuid references auth.users on delete set null,
  autor text not null default '' check (char_length(autor) <= 120),
  actualizada_por uuid references auth.users on delete set null,
  creada_en timestamptz not null default now(),
  actualizada_en timestamptz not null default now(),
  unique (sala, evento_id));
create index if not exists equia_minutas_sala
  on equia_minutas (sala, actualizada_en desc);
alter table equia_minutas replica identity full;
alter table equia_minutas enable row level security;
drop policy if exists leer_sala on equia_minutas;
create policy leer_sala on equia_minutas for select to authenticated
  using (public.equia_es_miembro(sala));
drop policy if exists crear_sala on equia_minutas;
create policy crear_sala on equia_minutas for insert to authenticated
  with check (creado_por = auth.uid() and actualizada_por = auth.uid()
              and public.equia_es_miembro(sala));
drop policy if exists editar_sala on equia_minutas;
create policy editar_sala on equia_minutas for update to authenticated
  using (public.equia_es_miembro(sala))
  with check (actualizada_por = auth.uid()
              and public.equia_es_miembro(sala));
drop policy if exists borrar_sala on equia_minutas;
create policy borrar_sala on equia_minutas for delete to authenticated
  using (public.equia_es_miembro(sala));
grant select, insert, update, delete on equia_minutas to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public'
                   and tablename = 'equia_minutas') then
    alter publication supabase_realtime add table public.equia_minutas;
  end if;
end $$;
notify pgrst, 'reload schema';


-- Clientes invitadas a la videollamada, sin cuenta.
-- Cada enlace lleva un token aleatorio (192 bits) en el fragmento
-- #reunion=...; aquí solo se guarda su hash SHA-256, con vigencia
-- (expira_en) y revocación (revocada_en). La invitada no tiene
-- cuenta ni acceso a equipo/chat/documentos/minuta/datos: la
-- función equia_validar_invitado_video solo devuelve el título,
-- fecha, hora, organizadora, vigencia y la sala de video de esa
-- reunión si el enlace sigue vigente y la reunión conserva
-- videollamada. Al revocar, la app además rota equia_eventos.
-- video_sala para que el enlace revocado no abra la reunión.
create extension if not exists pgcrypto with schema extensions;
create table if not exists equia_invitados_video(
  id uuid primary key default gen_random_uuid(),
  sala text not null check (char_length(sala) between 4 and 40),
  evento_id uuid not null references equia_eventos(id) on delete cascade,
  token_hash text not null unique check (token_hash ~ '^[a-f0-9]{64}$'),
  etiqueta text not null default '' check (char_length(etiqueta) <= 80),
  expira_en timestamptz not null,
  revocada_en timestamptz,
  creado_por uuid references auth.users on delete set null,
  autor text not null default '' check (char_length(autor) <= 120),
  creada_en timestamptz not null default now());
create index if not exists equia_invitados_video_evento
  on equia_invitados_video (sala, evento_id, creada_en desc);
alter table equia_invitados_video enable row level security;
drop policy if exists leer_sala on equia_invitados_video;
create policy leer_sala on equia_invitados_video for select to authenticated
  using (public.equia_es_miembro(sala));
drop policy if exists crear_sala on equia_invitados_video;
create policy crear_sala on equia_invitados_video for insert to authenticated
  with check (creado_por = auth.uid() and public.equia_es_miembro(sala)
              and exists (select 1 from equia_eventos ev
                          where ev.id = evento_id and ev.sala = sala
                            and ev.video_sala <> ''));
drop policy if exists editar_sala on equia_invitados_video;
create policy editar_sala on equia_invitados_video for update to authenticated
  using (public.equia_es_miembro(sala))
  with check (public.equia_es_miembro(sala));
drop policy if exists borrar_sala on equia_invitados_video;
create policy borrar_sala on equia_invitados_video for delete to authenticated
  using (public.equia_es_miembro(sala));
grant select, insert, update, delete on equia_invitados_video to authenticated;
-- Sin acceso anon a la tabla: la invitada solo puede validar su
-- token con esta función, que no expone sala, equipo ni datos.
create or replace function public.equia_validar_invitado_video(p_token text)
returns table (titulo text, fecha date, hora_inicio time, hora_fin time,
               autor text, expira_en timestamptz, video_sala text)
language sql security definer set search_path = public, extensions as $$
  select ev.titulo, ev.fecha, ev.hora_inicio, ev.hora_fin,
         ev.autor, inv.expira_en, ev.video_sala
  from equia_invitados_video inv
  join equia_eventos ev on ev.id = inv.evento_id and ev.sala = inv.sala
  where p_token ~ '^[a-f0-9]{32,64}$'
    and inv.token_hash = encode(digest(p_token, 'sha256'), 'hex')
    and inv.revocada_en is null
    and inv.expira_en > now()
    and ev.video_sala <> ''
  limit 1;
$$;
revoke all on function public.equia_validar_invitado_video(text) from public;
grant execute on function public.equia_validar_invitado_video(text)
  to anon, authenticated;
notify pgrst, 'reload schema';


-- Módulo Reuniones + sincronización con el calendario del teléfono.
-- Las reuniones siguen siendo eventos públicos de la sala en
-- equia_eventos, por eso aparecen en automático en Calendario.
-- es_reunion las distingue de un evento común aunque se quite el
-- enlace externo; la videollamada de EquIA va en video_sala y la
-- minuta en equia_minutas. Las reuniones nuevas nacen públicas con
-- video_sala desde la app.
alter table equia_eventos
  add column if not exists es_reunion boolean not null default false;
update equia_eventos
   set es_reunion = true
 where es_reunion = false
   and (coalesce(video_sala, '') <> ''
        or coalesce(enlace_reunion, '') <> ''
        or jsonb_array_length(coalesce(invitadas, '[]'::jsonb)) > 0);
create index if not exists equia_eventos_reuniones
  on equia_eventos (sala, es_reunion, fecha, hora_inicio);

-- Suscripción iCal privada por usuaria y sala.
-- El enlace lleva un token aleatorio de 192 bits; aquí solo se
-- guarda su hash SHA-256. El Worker equia-push sirve
-- /calendario/<token>.ics con service_role, valida el hash, que no
-- esté revocada y que la usuaria siga en la sala, y genera el .ics
-- con eventos/reuniones/tareas elegidos. Sin acceso anon a la tabla.
-- Apple/Google deciden cada cuánto refrescan la suscripción.
create table if not exists equia_calendario_suscripciones(
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users on delete cascade,
  sala text check (sala is null or char_length(sala) between 4 and 40),
  token_hash text not null unique check (token_hash ~ '^[a-f0-9]{64}$'),
  incluir_equipo boolean not null default true,
  incluir_privados boolean not null default true,
  incluir_tareas boolean not null default true,
  incluir_tareas_equipo boolean not null default true,
  zona_horaria text not null default 'America/Merida'
    check (char_length(zona_horaria) between 1 and 80),
  revocada_en timestamptz,
  creada_en timestamptz not null default now(),
  actualizada_en timestamptz not null default now(),
  ultimo_acceso_en timestamptz,
  check (incluir_equipo or incluir_privados or incluir_tareas
         or incluir_tareas_equipo));
create index if not exists equia_calendario_suscripciones_usuaria
  on equia_calendario_suscripciones (user_id, sala, revocada_en, creada_en desc);
alter table equia_calendario_suscripciones enable row level security;
drop policy if exists propia on equia_calendario_suscripciones;
create policy propia on equia_calendario_suscripciones
  for all to authenticated
  using (user_id = auth.uid()
         and (sala is null or public.equia_es_miembro(sala)))
  with check (user_id = auth.uid()
         and (sala is null or public.equia_es_miembro(sala)));
grant select, insert, update, delete
  on equia_calendario_suscripciones to authenticated;
grant select, insert, update, delete
  on equia_calendario_suscripciones to service_role;
-- El Worker lee con service_role para generar el .ics; se aseguran
-- los permisos de lectura de las tablas que usa (RLS no aplica a
-- service_role, pero sí necesita privilegios de tabla).
grant select on equia_backups to service_role;
grant select on equia_chat_miembros to service_role;
grant select on equia_eventos to service_role;
grant select on equia_tableros_compartidos to service_role;
notify pgrst, 'reload schema';


-- Roles, permisos, integraciones, API y reportes corporativos.
-- Roles por sala: administradora (todo + roles e integraciones),
-- editora (crea/edita; borra lo propio) y lectora (solo lectura del
-- equipo). La primera integrante de cada sala queda administradora;
-- las nuevas entran como editoras. Nadie puede autoasignarse rol ni
-- dejar la sala sin administradora.
alter table equia_chat_miembros
  add column if not exists rol text not null default 'editora'
  check (rol in ('administradora','editora','lectora'));
with primeras as (
  select distinct on (sala) sala, user_id
  from equia_chat_miembros
  order by sala, creada_en asc, user_id asc)
update equia_chat_miembros m set rol='administradora'
from primeras p
where m.sala=p.sala and m.user_id=p.user_id
  and not exists (select 1 from equia_chat_miembros a
                  where a.sala=m.sala and a.rol='administradora');

create or replace function public.equia_rol_sala(p_sala text)
returns text language sql stable security definer set search_path=public as $$
  select rol from public.equia_chat_miembros
  where sala=p_sala and user_id=auth.uid() limit 1
$$;
create or replace function public.equia_es_admin(p_sala text)
returns boolean language sql stable security definer set search_path=public as $$
  select coalesce(public.equia_rol_sala(p_sala)='administradora',false)
$$;
create or replace function public.equia_puede_editar(p_sala text)
returns boolean language sql stable security definer set search_path=public as $$
  select coalesce(public.equia_rol_sala(p_sala) in ('administradora','editora'),false)
$$;
revoke all on function public.equia_rol_sala(text) from public;
revoke all on function public.equia_es_admin(text) from public;
revoke all on function public.equia_puede_editar(text) from public;
grant execute on function public.equia_rol_sala(text) to authenticated;
grant execute on function public.equia_es_admin(text) to authenticated;
grant execute on function public.equia_puede_editar(text) to authenticated;

create or replace function public.equia_miembro_rol_guardia()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_admins int;
begin
  if tg_op='INSERT' then
    if not exists (select 1 from public.equia_chat_miembros where sala=new.sala) then
      new.rol='administradora';
    else
      new.rol='editora';
    end if;
    return new;
  end if;
  if tg_op='UPDATE' then
    if new.rol is distinct from old.rol then
      if not public.equia_es_admin(old.sala) then
        raise exception 'Solo una administradora puede cambiar roles';
      end if;
      if old.rol='administradora' and new.rol<>'administradora' then
        select count(*) into v_admins from public.equia_chat_miembros
        where sala=old.sala and rol='administradora';
        if v_admins<=1 then
          raise exception 'La sala debe conservar al menos una administradora';
        end if;
      end if;
    end if;
    return new;
  end if;
  if tg_op='DELETE' and old.rol='administradora' then
    select count(*) into v_admins from public.equia_chat_miembros
    where sala=old.sala and rol='administradora';
    if v_admins<=1 and exists (
      select 1 from public.equia_chat_miembros
      where sala=old.sala and user_id<>old.user_id) then
      raise exception 'Nombra otra administradora antes de salir de la sala';
    end if;
  end if;
  return old;
end $$;
drop trigger if exists equia_miembro_rol_guardia on equia_chat_miembros;
create trigger equia_miembro_rol_guardia
  before insert or update or delete on equia_chat_miembros
  for each row execute function public.equia_miembro_rol_guardia();

-- La administradora puede actualizar a otra integrante (rol); cada
-- quien sigue pudiendo actualizar su propio perfil. El trigger impide
-- que una no administradora cambie roles.
drop policy if exists actualizar_propia on equia_chat_miembros;
drop policy if exists actualizar_sala_admin on equia_chat_miembros;
create policy actualizar_sala_admin on equia_chat_miembros
  for update to authenticated
  using (user_id=auth.uid() or public.equia_es_admin(sala))
  with check (user_id=auth.uid() or public.equia_es_admin(sala));

-- Permisos de escritura por rol en el contenido compartido.
-- Lectora: select. Editora: insert/update y delete de lo propio.
-- Administradora: todo.
drop policy if exists escribir_sala on equia_mensajes;
create policy escribir_sala on equia_mensajes for insert to authenticated
  with check (auth.uid()=user_id and public.equia_puede_editar(sala));
drop policy if exists borrar_propio on equia_mensajes;
create policy borrar_propio on equia_mensajes for delete to authenticated
  using (auth.uid()=user_id or public.equia_es_admin(sala));

drop policy if exists crear_sala on equia_tableros_compartidos;
create policy crear_sala on equia_tableros_compartidos for insert to authenticated
  with check (creado_por=auth.uid() and actualizada_por=auth.uid()
              and public.equia_puede_editar(sala));
drop policy if exists editar_sala on equia_tableros_compartidos;
create policy editar_sala on equia_tableros_compartidos for update to authenticated
  using (public.equia_puede_editar(sala))
  with check (actualizada_por=auth.uid() and public.equia_puede_editar(sala));
drop policy if exists borrar_sala on equia_tableros_compartidos;
create policy borrar_sala on equia_tableros_compartidos for delete to authenticated
  using (creado_por=auth.uid() or public.equia_es_admin(sala));

drop policy if exists subir_sala on equia_documentos;
create policy subir_sala on equia_documentos for insert to authenticated
  with check (user_id=auth.uid() and public.equia_puede_editar(sala));
drop policy if exists borrar_propio on equia_documentos;
create policy borrar_propio on equia_documentos for delete to authenticated
  using (user_id=auth.uid() or public.equia_es_admin(sala));
drop policy if exists equia_documentos_subir on storage.objects;
create policy equia_documentos_subir on storage.objects for insert to authenticated
  with check (bucket_id='equia-documentos'
    and public.equia_puede_editar((storage.foldername(name))[1]));
drop policy if exists equia_documentos_borrar on storage.objects;
create policy equia_documentos_borrar on storage.objects for delete to authenticated
  using (bucket_id='equia-documentos'
    and (owner=auth.uid()
         or public.equia_es_admin((storage.foldername(name))[1])));

drop policy if exists comentar_sala on equia_tarea_comentarios;
create policy comentar_sala on equia_tarea_comentarios for insert to authenticated
  with check (user_id=auth.uid() and public.equia_puede_editar(sala));
drop policy if exists borrar_propio on equia_tarea_comentarios;
create policy borrar_propio on equia_tarea_comentarios for delete to authenticated
  using (user_id=auth.uid() or public.equia_es_admin(sala));

drop policy if exists crear_sala on equia_proyectos;
create policy crear_sala on equia_proyectos for insert to authenticated
  with check (creado_por=auth.uid() and actualizada_por=auth.uid()
              and public.equia_puede_editar(sala));
drop policy if exists editar_sala on equia_proyectos;
create policy editar_sala on equia_proyectos for update to authenticated
  using (public.equia_puede_editar(sala))
  with check (actualizada_por=auth.uid() and public.equia_puede_editar(sala));
drop policy if exists borrar_sala on equia_proyectos;
create policy borrar_sala on equia_proyectos for delete to authenticated
  using (creado_por=auth.uid() or public.equia_es_admin(sala));

drop policy if exists comentar_sala on equia_proyecto_comentarios;
create policy comentar_sala on equia_proyecto_comentarios for insert to authenticated
  with check (user_id=auth.uid() and public.equia_puede_editar(sala));
drop policy if exists borrar_propio on equia_proyecto_comentarios;
create policy borrar_propio on equia_proyecto_comentarios for delete to authenticated
  using (user_id=auth.uid() or public.equia_es_admin(sala));

drop policy if exists crear_sala on equia_eventos;
create policy crear_sala on equia_eventos for insert to authenticated
  with check (creado_por=auth.uid() and actualizada_por=auth.uid()
              and public.equia_puede_editar(sala));
drop policy if exists editar_propio on equia_eventos;
create policy editar_propio on equia_eventos for update to authenticated
  using ((creado_por=auth.uid() or public.equia_es_admin(sala))
         and public.equia_puede_editar(sala))
  with check (actualizada_por=auth.uid() and public.equia_puede_editar(sala));
drop policy if exists borrar_propio on equia_eventos;
create policy borrar_propio on equia_eventos for delete to authenticated
  using (creado_por=auth.uid() or public.equia_es_admin(sala));

drop policy if exists crear_propio on equia_eventos_ocupados;
create policy crear_propio on equia_eventos_ocupados for insert to authenticated
  with check (user_id=auth.uid() and public.equia_es_miembro(sala));
drop policy if exists editar_propio on equia_eventos_ocupados;
create policy editar_propio on equia_eventos_ocupados for update to authenticated
  using (user_id=auth.uid() and public.equia_es_miembro(sala))
  with check (user_id=auth.uid() and public.equia_es_miembro(sala));
drop policy if exists borrar_propio on equia_eventos_ocupados;
create policy borrar_propio on equia_eventos_ocupados for delete to authenticated
  using (user_id=auth.uid() or public.equia_es_admin(sala));

drop policy if exists crear_sala on equia_minutas;
create policy crear_sala on equia_minutas for insert to authenticated
  with check (creado_por=auth.uid() and actualizada_por=auth.uid()
              and public.equia_puede_editar(sala));
drop policy if exists editar_sala on equia_minutas;
create policy editar_sala on equia_minutas for update to authenticated
  using (public.equia_puede_editar(sala))
  with check (actualizada_por=auth.uid() and public.equia_puede_editar(sala));
drop policy if exists borrar_sala on equia_minutas;
create policy borrar_sala on equia_minutas for delete to authenticated
  using (creado_por=auth.uid() or public.equia_es_admin(sala));

drop policy if exists crear_sala on equia_invitados_video;
create policy crear_sala on equia_invitados_video for insert to authenticated
  with check (creado_por=auth.uid() and public.equia_puede_editar(sala)
              and exists (select 1 from equia_eventos ev
                          where ev.id=evento_id and ev.sala=sala
                            and ev.video_sala<>''));
drop policy if exists editar_sala on equia_invitados_video;
create policy editar_sala on equia_invitados_video for update to authenticated
  using (public.equia_puede_editar(sala))
  with check (public.equia_puede_editar(sala));
drop policy if exists borrar_sala on equia_invitados_video;
create policy borrar_sala on equia_invitados_video for delete to authenticated
  using (creado_por=auth.uid() or public.equia_es_admin(sala));

drop policy if exists crear_sala on equia_ventas;
create policy crear_sala on equia_ventas for insert to authenticated
  with check (creado_por=auth.uid() and actualizada_por=auth.uid()
              and public.equia_puede_editar(sala));
drop policy if exists editar_sala on equia_ventas;
create policy editar_sala on equia_ventas for update to authenticated
  using (public.equia_puede_editar(sala))
  with check (actualizada_por=auth.uid() and public.equia_puede_editar(sala));
drop policy if exists borrar_sala on equia_ventas;
create policy borrar_sala on equia_ventas for delete to authenticated
  using (creado_por=auth.uid() or public.equia_es_admin(sala));

drop policy if exists crear_sala on equia_objetivos_ventas;
create policy crear_sala on equia_objetivos_ventas for insert to authenticated
  with check (creado_por=auth.uid() and actualizada_por=auth.uid()
              and public.equia_puede_editar(sala));
drop policy if exists editar_sala on equia_objetivos_ventas;
create policy editar_sala on equia_objetivos_ventas for update to authenticated
  using (public.equia_puede_editar(sala))
  with check (actualizada_por=auth.uid() and public.equia_puede_editar(sala));
drop policy if exists borrar_sala on equia_objetivos_ventas;
create policy borrar_sala on equia_objetivos_ventas for delete to authenticated
  using (creado_por=auth.uid() or public.equia_es_admin(sala));

drop policy if exists crear_sala on equia_plan_trabajo;
create policy crear_sala on equia_plan_trabajo for insert to authenticated
  with check (creado_por=auth.uid() and actualizada_por=auth.uid()
              and public.equia_puede_editar(sala));
drop policy if exists editar_sala on equia_plan_trabajo;
create policy editar_sala on equia_plan_trabajo for update to authenticated
  using (public.equia_puede_editar(sala))
  with check (actualizada_por=auth.uid() and public.equia_puede_editar(sala));
drop policy if exists borrar_sala on equia_plan_trabajo;
create policy borrar_sala on equia_plan_trabajo for delete to authenticated
  using (creado_por=auth.uid() or public.equia_es_admin(sala));

-- Integraciones salientes: Slack, Zapier, Make o webhook genérico.
-- Solo administradoras ven/gestionan URL y secreto. Gmail se usa con
-- enlaces de redactar (sin OAuth ni lectura de correo).
create table if not exists equia_integraciones(
  id uuid primary key default gen_random_uuid(),
  sala text not null check (char_length(sala) between 4 and 40),
  tipo text not null check (tipo in ('slack','zapier','webhook')),
  nombre text not null default '' check (char_length(nombre)<=80),
  url text not null check (url ~ '^https://' and char_length(url)<=1000),
  secreto text not null default '' check (char_length(secreto)<=200),
  eventos text[] not null default array['venta','proyecto','reunion','documento','minuta'],
  activa boolean not null default true,
  creado_por uuid references auth.users on delete set null,
  ultima_entrega_en timestamptz,
  ultimo_estado text not null default '' check (char_length(ultimo_estado)<=200),
  creada_en timestamptz not null default now(),
  actualizada_en timestamptz not null default now(),
  check (cardinality(eventos) between 1 and 8));
create index if not exists equia_integraciones_sala
  on equia_integraciones(sala,activa,creada_en desc);
alter table equia_integraciones enable row level security;
drop policy if exists admin_sala on equia_integraciones;
create policy admin_sala on equia_integraciones for all to authenticated
  using (public.equia_es_admin(sala))
  with check (public.equia_es_admin(sala)
              and (creado_por is null or creado_por=auth.uid()));
grant select,insert,update,delete on equia_integraciones to authenticated;
grant select,insert,update,delete on equia_integraciones to service_role;

create table if not exists equia_integracion_eventos(
  id uuid primary key default gen_random_uuid(),
  integracion_id uuid not null references equia_integraciones(id) on delete cascade,
  sala text not null,
  tipo text not null check (char_length(tipo)<=40),
  payload jsonb not null default '{}'::jsonb,
  intentos int not null default 0,
  procesado_en timestamptz,
  ultimo_error text not null default '' check (char_length(ultimo_error)<=300),
  creada_en timestamptz not null default now());
create index if not exists equia_integracion_eventos_pendientes
  on equia_integracion_eventos(procesado_en,intentos,creada_en);
alter table equia_integracion_eventos enable row level security;
drop policy if exists admin_sala on equia_integracion_eventos;
create policy admin_sala on equia_integracion_eventos for all to authenticated
  using (public.equia_es_admin(sala))
  with check (public.equia_es_admin(sala));
grant select,insert,update,delete on equia_integracion_eventos to authenticated;
grant select,insert,update,delete on equia_integracion_eventos to service_role;

create or replace function public.equia_integracion_encolar(
  p_sala text,p_tipo text,p_payload jsonb)
returns void language plpgsql security definer set search_path=public as $$
begin
  insert into public.equia_integracion_eventos(integracion_id,sala,tipo,payload)
  select id,p_sala,p_tipo,p_payload
  from public.equia_integraciones
  where sala=p_sala and activa and p_tipo=any(eventos);
end $$;
revoke all on function public.equia_integracion_encolar(text,text,jsonb) from public;

create or replace function public.equia_integracion_venta()
returns trigger language plpgsql security definer set search_path=public as $$
declare r record;
begin
  r:=coalesce(new,old);
  perform public.equia_integracion_encolar(r.sala,'venta',jsonb_build_object(
    'evento','venta','accion',lower(tg_op),'id',r.id,'app',r.app,'plan',r.plan,
    'monto',r.monto,'cantidad',r.cantidad,'total',r.monto*r.cantidad,
    'fecha',r.fecha,'persona',r.persona,'canal',r.canal,'estado',r.estado,
    'texto','EquIA · Venta '||lower(tg_op)||': '||r.app||' · '||r.estado));
  return r;
end $$;
drop trigger if exists equia_integracion_venta on equia_ventas;
create trigger equia_integracion_venta after insert or update or delete on equia_ventas
  for each row execute function public.equia_integracion_venta();

create or replace function public.equia_integracion_proyecto()
returns trigger language plpgsql security definer set search_path=public as $$
declare r record;
begin
  r:=coalesce(new,old);
  perform public.equia_integracion_encolar(r.sala,'proyecto',jsonb_build_object(
    'evento','proyecto','accion',lower(tg_op),'id',r.id,'nombre',r.nombre,
    'estado',r.estado,'prioridad',r.prioridad,'fecha_fin',r.fecha_fin,
    'texto','EquIA · Proyecto '||lower(tg_op)||': '||r.nombre||' · '||r.estado));
  return r;
end $$;
drop trigger if exists equia_integracion_proyecto on equia_proyectos;
create trigger equia_integracion_proyecto after insert or update or delete on equia_proyectos
  for each row execute function public.equia_integracion_proyecto();

create or replace function public.equia_integracion_evento()
returns trigger language plpgsql security definer set search_path=public as $$
declare r record;
begin
  r:=coalesce(new,old);
  perform public.equia_integracion_encolar(r.sala,
    case when r.es_reunion then 'reunion' else 'evento' end,
    jsonb_build_object('evento',case when r.es_reunion then 'reunion' else 'evento' end,
      'accion',lower(tg_op),'id',r.id,'titulo',r.titulo,'fecha',r.fecha,
      'hora_inicio',r.hora_inicio,'hora_fin',r.hora_fin,'lugar',r.lugar,
      'texto','EquIA · '||case when r.es_reunion then 'Reunión ' else 'Evento ' end
        ||lower(tg_op)||': '||r.titulo));
  return r;
end $$;
drop trigger if exists equia_integracion_evento on equia_eventos;
create trigger equia_integracion_evento after insert or update or delete on equia_eventos
  for each row execute function public.equia_integracion_evento();

create or replace function public.equia_integracion_documento()
returns trigger language plpgsql security definer set search_path=public as $$
declare r record;
begin
  r:=coalesce(new,old);
  perform public.equia_integracion_encolar(r.sala,'documento',jsonb_build_object(
    'evento','documento','accion',lower(tg_op),'id',r.id,'nombre',r.nombre,
    'autor',r.autor,'texto','EquIA · Documento '||lower(tg_op)||': '||r.nombre));
  return r;
end $$;
drop trigger if exists equia_integracion_documento on equia_documentos;
create trigger equia_integracion_documento after insert or update or delete on equia_documentos
  for each row execute function public.equia_integracion_documento();

create or replace function public.equia_integracion_minuta()
returns trigger language plpgsql security definer set search_path=public as $$
declare r record;
begin
  r:=coalesce(new,old);
  perform public.equia_integracion_encolar(r.sala,'minuta',jsonb_build_object(
    'evento','minuta','accion',lower(tg_op),'id',r.id,'evento_id',r.evento_id,
    'titulo',r.titulo,'acuerdos',jsonb_array_length(coalesce(r.acuerdos,'[]'::jsonb)),
    'texto','EquIA · Minuta '||lower(tg_op)||': '||r.titulo));
  return r;
end $$;
drop trigger if exists equia_integracion_minuta on equia_minutas;
create trigger equia_integracion_minuta after insert or update or delete on equia_minutas
  for each row execute function public.equia_integracion_minuta();

-- Tokens de API entrante (Zapier/Make/scripts). Solo hash en base;
-- el Worker valida y crea acciones, eventos o ventas en la sala.
create table if not exists equia_api_tokens(
  id uuid primary key default gen_random_uuid(),
  sala text not null check (char_length(sala) between 4 and 40),
  nombre text not null default '' check (char_length(nombre)<=80),
  token_hash text not null unique check (token_hash ~ '^[a-f0-9]{64}$'),
  alcances text[] not null default array['acciones','eventos','ventas'],
  creado_por uuid references auth.users on delete set null,
  expira_en timestamptz,
  revocado_en timestamptz,
  ultimo_uso_en timestamptz,
  creada_en timestamptz not null default now(),
  check (cardinality(alcances) between 1 and 3));
create index if not exists equia_api_tokens_sala
  on equia_api_tokens(sala,revocado_en,creada_en desc);
alter table equia_api_tokens enable row level security;
drop policy if exists admin_sala on equia_api_tokens;
create policy admin_sala on equia_api_tokens for all to authenticated
  using (public.equia_es_admin(sala))
  with check (public.equia_es_admin(sala)
              and (creado_por is null or creado_por=auth.uid()));
grant select,insert,update,delete on equia_api_tokens to authenticated;
grant select,insert,update,delete on equia_api_tokens to service_role;
grant select,insert,update,delete on equia_ventas to service_role;
grant select,insert,update,delete on equia_eventos to service_role;
grant select,insert,update,delete on equia_plan_trabajo to service_role;
notify pgrst,'reload schema';

-- Planes de venta EquIA: Freelance $99 MXN/mes o $990/año (hasta 3
-- usuarias) y Emprendedora $299 MXN/mes o $2,990/año (hasta 10).
-- Precio por equipo/sala, no por usuaria. Anual = 10 meses.
-- Prueba gratuita de 7 días para equipos nuevos. Erika y Melissa
-- tienen acceso vitalicio gratuito. La activación por pago la escribe
-- service_role (cron de Mercado Pago) en equia_activadas por correo:
-- $99 freelance +30 días, $990 freelance +365, $299 emprendedora
-- +30, $2,990 emprendedora +365; nunca acortar un vitalicio 2099.
create table if not exists equia_activadas(
  correo text primary key check (correo=lower(correo) and char_length(correo) between 3 and 254),
  plan text not null check (plan in ('prueba','freelance','emprendedora','vitalicio')),
  plan_prueba text check (plan_prueba is null or plan_prueba in ('freelance','emprendedora')),
  limite_usuarios int not null check (limite_usuarios between 1 and 10),
  sala text check (sala is null or char_length(sala) between 4 and 40),
  vence_en date not null,
  creada_en timestamptz not null default now(),
  actualizada_en timestamptz not null default now());
create index if not exists equia_activadas_sala on equia_activadas(sala,vence_en desc);
alter table equia_activadas enable row level security;
drop policy if exists leer_propia_o_sala on equia_activadas;
create policy leer_propia_o_sala on equia_activadas for select to authenticated
  using (correo=lower(coalesce(auth.jwt()->>'email',''))
         or (sala is not null and public.equia_es_miembro(sala)));
grant select on equia_activadas to authenticated;
grant select,insert,update,delete on equia_activadas to service_role;
insert into equia_activadas(correo,plan,limite_usuarios,vence_en) values
  ('erikaxingu@outlook.com','vitalicio',10,'2099-12-31'),
  ('melissaruiz633@gmail.com','vitalicio',10,'2099-12-31')
on conflict (correo) do update set plan='vitalicio',limite_usuarios=10,
  vence_en='2099-12-31',actualizada_en=now();

create or replace function public.equia_estado_plan(p_sala text default null)
returns table(plan text,vence_en date,limite_usuarios int,sala text)
language sql stable security definer set search_path=public as $$
  select a.plan,a.vence_en,a.limite_usuarios,a.sala
  from public.equia_activadas a
  where a.correo=lower(coalesce(auth.jwt()->>'email',''))
     or (p_sala is not null and a.sala=p_sala
         and public.equia_es_miembro(p_sala))
  order by (a.vence_en>=current_date) desc,a.limite_usuarios desc,a.vence_en desc
  limit 1
$$;
revoke all on function public.equia_estado_plan(text) from public;
grant execute on function public.equia_estado_plan(text) to authenticated;

create or replace function public.equia_iniciar_prueba(
  p_plan text default 'freelance',p_sala text default null)
returns table(plan text,vence_en date,limite_usuarios int,sala text)
language plpgsql security definer set search_path=public as $$
declare
  v_correo text:=lower(coalesce(auth.jwt()->>'email',''));
  v_plan text:=case when p_plan='emprendedora' then 'emprendedora' else 'freelance' end;
  v_limite int:=case when p_plan='emprendedora' then 10 else 3 end;
  v_fila public.equia_activadas%rowtype;
begin
  if v_correo='' then raise exception 'Inicia sesión para activar tu prueba'; end if;
  -- Si la sala ya tiene plan activo, se devuelve ese (las integrantes
  -- heredan el plan del equipo y no consumen prueba propia).
  if p_sala is not null then
    select * into v_fila from public.equia_activadas
     where sala=p_sala and vence_en>=current_date
     order by limite_usuarios desc,vence_en desc limit 1;
    if found then
      return query select v_fila.plan,v_fila.vence_en,v_fila.limite_usuarios,v_fila.sala;
      return;
    end if;
    -- Una sala que ya tuvo prueba/plan vencido no genera otra prueba
    -- con otra integrante; debe renovar la administradora.
    if exists(select 1 from public.equia_activadas where sala=p_sala)
       and exists(select 1 from public.equia_chat_miembros where sala=p_sala) then
      select * into v_fila from public.equia_activadas
       where sala=p_sala order by vence_en desc limit 1;
      return query select v_fila.plan,v_fila.vence_en,v_fila.limite_usuarios,v_fila.sala;
      return;
    end if;
  end if;
  insert into public.equia_activadas(correo,plan,plan_prueba,limite_usuarios,sala,vence_en)
  values(v_correo,'prueba',v_plan,v_limite,p_sala,current_date+6)
  on conflict (correo) do update
    set sala=coalesce(public.equia_activadas.sala,excluded.sala),
        actualizada_en=now()
  returning * into v_fila;
  return query select v_fila.plan,v_fila.vence_en,v_fila.limite_usuarios,v_fila.sala;
end $$;
revoke all on function public.equia_iniciar_prueba(text,text) from public;
grant execute on function public.equia_iniciar_prueba(text,text) to authenticated;

create or replace function public.equia_vincular_plan(p_sala text)
returns void language plpgsql security definer set search_path=public as $$
begin
  update public.equia_activadas
     set sala=p_sala,actualizada_en=now()
   where correo=lower(coalesce(auth.jwt()->>'email',''))
     and vence_en>=current_date
     and (sala is null or sala=p_sala);
end $$;
revoke all on function public.equia_vincular_plan(text) from public;
grant execute on function public.equia_vincular_plan(text) to authenticated;

-- Límite de usuarias por sala según el plan activo del equipo.
create or replace function public.equia_limite_sala_guardia()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_limite int; v_total int;
begin
  if exists(select 1 from public.equia_chat_miembros
            where sala=new.sala and user_id=new.user_id) then
    return new;
  end if;
  select max(limite_usuarios) into v_limite
    from public.equia_activadas
   where sala=new.sala and vence_en>=current_date;
  if v_limite is null and exists(
      select 1 from public.equia_chat_miembros m
      where m.sala=new.sala
        and lower(coalesce(m.correo,'')) in
          ('erikaxingu@outlook.com','melissaruiz633@gmail.com')) then
    v_limite:=10;
  end if;
  -- Sin plan activo todavía (sala nueva en prueba por vincular):
  -- se permite arrancar con el límite Freelance.
  v_limite:=coalesce(v_limite,3);
  select count(*) into v_total from public.equia_chat_miembros where sala=new.sala;
  if v_total>=v_limite then
    raise exception 'Tu plan permite hasta % usuarias en esta sala. Sube a Emprendedora (hasta 10) en Perfil → Mi plan.',v_limite;
  end if;
  return new;
end $$;
drop trigger if exists equia_limite_sala_guardia on equia_chat_miembros;
create trigger equia_limite_sala_guardia
  before insert on equia_chat_miembros
  for each row execute function public.equia_limite_sala_guardia();
notify pgrst,'reload schema';
