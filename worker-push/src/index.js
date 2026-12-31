// EquIA — Worker de notificaciones push (app cerrada) y suscripción iCal segura.
// Cron cada minuto: lee la cola equia_push_eventos de Supabase
// (service_role), que los triggers llenan al llegar un mensaje de chat,
// un cambio en tableros/tareas compartidas, un documento nuevo o una
// integrante nueva. Envía Web Push cifrado (RFC 8291 aes128gcm) firmado
// con VAPID (RFC 8292) a las demás integrantes de la sala que tengan
// ese aviso encendido. Además, a las 9:00 hora local de cada dispositivo
// manda el resumen de fechas (vencidas, hoy, mañana, atoradas).
// Secrets (nunca en el repo): SUPABASE_SERVICE_KEY, VAPID_PRIVATE_KEY.
// Vars: SUPABASE_URL, VAPID_PUBLIC_KEY, VAPID_SUBJECT, APP_URL.

// ---------- utilidades base64url ----------
export function b64uADatos(s) {
  const pad = '='.repeat((4 - (s.length % 4)) % 4);
  const bin = atob((s + pad).replace(/-/g, '+').replace(/_/g, '/'));
  return Uint8Array.from(bin, (c) => c.charCodeAt(0));
}
export function datosAB64u(buf) {
  const b = new Uint8Array(buf);
  let s = '';
  b.forEach((c) => { s += String.fromCharCode(c); });
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}
const concat = (...partes) => {
  const total = partes.reduce((n, p) => n + p.length, 0);
  const out = new Uint8Array(total);
  let o = 0;
  for (const p of partes) { out.set(p, o); o += p.length; }
  return out;
};

// ---------- hora local por zona horaria ----------
export function horaLocal(ahora, tz) {
  try {
    const partes = new Intl.DateTimeFormat('en-CA', {
      timeZone: tz || 'America/Mexico_City',
      year: 'numeric', month: '2-digit', day: '2-digit',
      hour: '2-digit', minute: '2-digit', hourCycle: 'h23'
    }).formatToParts(ahora);
    const v = {};
    for (const p of partes) v[p.type] = p.value;
    return {
      fecha: `${v.year}-${v.month}-${v.day}`,
      minutos: Number(v.hour) * 60 + Number(v.minute)
    };
  } catch {
    return horaLocal(ahora, 'America/Mexico_City');
  }
}

// ---------- VAPID (JWT ES256) ----------
async function clavePrivadaVapid(env) {
  const publica = b64uADatos(env.VAPID_PUBLIC_KEY); // 65 bytes: 0x04|X|Y
  const jwk = {
    kty: 'EC', crv: 'P-256',
    x: datosAB64u(publica.slice(1, 33)),
    y: datosAB64u(publica.slice(33, 65)),
    d: env.VAPID_PRIVATE_KEY,
    ext: true
  };
  return crypto.subtle.importKey('jwk', jwk,
    { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
}
export async function jwtVapid(env, endpoint) {
  const enc = new TextEncoder();
  const cab = datosAB64u(enc.encode(JSON.stringify({ typ: 'JWT', alg: 'ES256' })));
  const aud = new URL(endpoint).origin;
  const cuerpo = datosAB64u(enc.encode(JSON.stringify({
    aud,
    exp: Math.floor(Date.now() / 1000) + 12 * 60 * 60,
    sub: env.VAPID_SUBJECT || 'mailto:notificaciones@app-equia.pages.dev'
  })));
  const firma = await crypto.subtle.sign(
    { name: 'ECDSA', hash: 'SHA-256' },
    await clavePrivadaVapid(env),
    enc.encode(`${cab}.${cuerpo}`));
  return `${cab}.${cuerpo}.${datosAB64u(firma)}`;
}

// ---------- cifrado Web Push (RFC 8291, aes128gcm) ----------
async function hkdf(salt, ikm, info, largo) {
  const clave = await crypto.subtle.importKey('raw', ikm, 'HKDF', false, ['deriveBits']);
  const bits = await crypto.subtle.deriveBits(
    { name: 'HKDF', hash: 'SHA-256', salt, info }, clave, largo * 8);
  return new Uint8Array(bits);
}
export async function cifrarPush(payload, p256dhB64, authB64) {
  const enc = new TextEncoder();
  const uaPublica = b64uADatos(p256dhB64);
  const authSecret = b64uADatos(authB64);
  const efimero = await crypto.subtle.generateKey(
    { name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']);
  const asPublica = new Uint8Array(
    await crypto.subtle.exportKey('raw', efimero.publicKey));
  const uaClave = await crypto.subtle.importKey('raw', uaPublica,
    { name: 'ECDH', namedCurve: 'P-256' }, false, []);
  const secreto = new Uint8Array(await crypto.subtle.deriveBits(
    { name: 'ECDH', public: uaClave }, efimero.privateKey, 256));
  const infoClave = concat(enc.encode('WebPush: info\0'), uaPublica, asPublica);
  const ikm = await hkdf(authSecret, secreto, infoClave, 32);
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const cek = await hkdf(salt, ikm, enc.encode('Content-Encoding: aes128gcm\0'), 16);
  const nonce = await hkdf(salt, ikm, enc.encode('Content-Encoding: nonce\0'), 12);
  const claro = concat(enc.encode(payload), new Uint8Array([2])); // delimitador final
  const claveAes = await crypto.subtle.importKey('raw', cek, 'AES-GCM', false, ['encrypt']);
  const cifrado = new Uint8Array(await crypto.subtle.encrypt(
    { name: 'AES-GCM', iv: nonce }, claveAes, claro));
  const rs = new Uint8Array(4);
  new DataView(rs.buffer).setUint32(0, 4096);
  return concat(salt, rs, new Uint8Array([asPublica.length]), asPublica, cifrado);
}

async function enviarPush(env, sub, aviso) {
  const payload = JSON.stringify({
    title: aviso.titulo,
    body: aviso.cuerpo,
    vista: aviso.vista || 'inicio',
    tag: aviso.tag || 'equia',
    url: (env.APP_URL || 'https://app-equia.pages.dev') + '/?vista=' + (aviso.vista || 'inicio')
  });
  const cuerpo = await cifrarPush(payload, sub.p256dh, sub.auth);
  const jwt = await jwtVapid(env, sub.endpoint);
  return fetch(sub.endpoint, {
    method: 'POST',
    headers: {
      Authorization: `vapid t=${jwt}, k=${env.VAPID_PUBLIC_KEY}`,
      'Content-Encoding': 'aes128gcm',
      'Content-Type': 'application/octet-stream',
      TTL: '86400',
      Urgency: aviso.tipo === 'chat' ? 'high' : 'normal'
    },
    body: cuerpo
  });
}

// ---------- Supabase REST (service_role) ----------
function cabeceras(env, extra = {}) {
  return {
    apikey: env.SUPABASE_SERVICE_KEY,
    Authorization: `Bearer ${env.SUPABASE_SERVICE_KEY}`,
    'Content-Type': 'application/json',
    ...extra
  };
}
async function leer(env, ruta) {
  const r = await fetch(`${env.SUPABASE_URL}/rest/v1/${ruta}`,
    { headers: cabeceras(env) });
  if (!r.ok) throw new Error(`Supabase ${ruta} ${r.status}`);
  return r.json();
}
async function borrarSuscripcion(env, endpoint) {
  await fetch(`${env.SUPABASE_URL}/rest/v1/equia_push_subs?endpoint=eq.${encodeURIComponent(endpoint)}`,
    { method: 'DELETE', headers: cabeceras(env) }).catch(() => {});
}

// Envía a una suscripción con reintentos; devuelve 'ok' | 'invalida' | 'error'.
const dormir = (ms) => new Promise((r) => setTimeout(r, ms));
async function entregar(env, sub, aviso) {
  for (let intento = 0; intento < 3; intento++) {
    if (intento) await dormir(intento * 2000);
    try {
      const r = await enviarPush(env, sub, aviso);
      if (r.status === 200 || r.status === 201 || r.status === 202) return 'ok';
      if (r.status === 404 || r.status === 410) return 'invalida';
      if (r.status !== 429 && r.status < 500) return 'error';
    } catch { /* red: reintentar */ }
  }
  return 'error';
}

// ---------- eventos de la sala (chat, tareas, documentos, equipo) ----------
const PREF_POR_TIPO = { chat: 'chat', equipo: 'equipo', documentos: 'documentos' };

async function procesarEventos(env) {
  const eventos = await leer(env,
    'equia_push_eventos?select=*&procesado_en=is.null&intentos=lt.5&order=creada_en.asc&limit=50');
  const resumen = { eventos: eventos.length, enviados: 0, invalidas: 0, errores: 0 };
  if (!eventos.length) return resumen;
  // Suscripciones y membresías de las salas involucradas, una sola lectura.
  const salas = [...new Set(eventos.map((e) => e.sala))];
  const enSalas = `in.(${salas.map((s) => `"${s}"`).join(',')})`;
  const miembros = await leer(env,
    `equia_chat_miembros?select=sala,user_id&sala=${encodeURIComponent(enSalas)}`);
  const subs = await leer(env, 'equia_push_subs?select=*&limit=1000');
  const subsPorUsuaria = new Map();
  for (const s of subs) {
    if (!subsPorUsuaria.has(s.user_id)) subsPorUsuaria.set(s.user_id, []);
    subsPorUsuaria.get(s.user_id).push(s);
  }
  for (const ev of eventos) {
    const pref = PREF_POR_TIPO[ev.tipo] || 'equipo';
    const destinatarias = miembros
      .filter((m) => m.sala === ev.sala && m.user_id !== ev.actor_id)
      .map((m) => m.user_id);
    let huboError = false;
    for (const userId of destinatarias) {
      for (const sub of subsPorUsuaria.get(userId) || []) {
        if (!sub[pref]) continue;
        const r = await entregar(env, sub, {
          tipo: ev.tipo, titulo: ev.titulo, cuerpo: ev.cuerpo,
          vista: ev.vista, tag: ev.tag || `equia-${ev.tipo}-${ev.id}`
        });
        if (r === 'ok') resumen.enviados++;
        else if (r === 'invalida') { resumen.invalidas++; await borrarSuscripcion(env, sub.endpoint); }
        else { resumen.errores++; huboError = true; }
      }
    }
    // Marcar procesado; si hubo errores temporales, reintentar en el
    // siguiente minuto hasta 5 intentos (puede duplicar a quien sí recibió).
    const parche = huboError && ev.intentos + 1 < 5
      ? { intentos: ev.intentos + 1 }
      : { intentos: ev.intentos + 1, procesado_en: new Date().toISOString() };
    await fetch(`${env.SUPABASE_URL}/rest/v1/equia_push_eventos?id=eq.${ev.id}`, {
      method: 'PATCH', headers: cabeceras(env), body: JSON.stringify(parche)
    }).catch(() => {});
  }
  return resumen;
}

// ---------- resumen diario de fechas (9:00 hora local) ----------
const norm = (s) => (s || '').trim().toLowerCase()
  .normalize('NFD').replace(/[\u0300-\u036f]/g, '');
function esParaElla(responsables, nombre) {
  const mio = norm(nombre);
  if (!mio) return false;
  return String(responsables || '').split(/\s*(?:·|-|,|\/)\s*/)
    .some((n) => norm(n) === mio || norm(n) === mio.split(' ')[0]);
}
export function resumenFechas(tareas, hoy, manana) {
  const avisos = [];
  for (const t of tareas) {
    if (!t || t.e >= 3) continue;
    if (t.f && t.f < hoy) avisos.push(`Vencida: ${t.t}`);
    else if (t.f === hoy) avisos.push(`Para hoy: ${t.t}`);
    else if (t.f === manana) avisos.push(`Vence mañana: ${t.t}`);
    else if (t.e === 2) avisos.push(`Atorada: ${t.t}`);
  }
  return avisos;
}
async function reclamarEnvioFechas(env, endpoint, fecha) {
  const r = await fetch(`${env.SUPABASE_URL}/rest/v1/equia_push_envios`, {
    method: 'POST',
    headers: cabeceras(env, { Prefer: 'resolution=ignore-duplicates,return=representation' }),
    body: JSON.stringify({ endpoint, tipo: 'fechas', fecha_local: fecha })
  });
  if (!r.ok) return false;
  const filas = await r.json().catch(() => []);
  return Array.isArray(filas) && filas.length > 0;
}
async function procesarFechas(env, ahora) {
  const subs = await leer(env, 'equia_push_subs?select=*&fechas=is.true&limit=1000');
  const resumen = { revisadas: 0, enviados: 0 };
  for (const sub of subs) {
    const local = horaLocal(ahora, sub.tz);
    if (local.minutos < 9 * 60 || local.minutos >= 9 * 60 + 10) continue;
    resumen.revisadas++;
    if (!await reclamarEnvioFechas(env, sub.endpoint, local.fecha)) continue;
    const manana = new Date(`${local.fecha}T12:00:00Z`);
    manana.setUTCDate(manana.getUTCDate() + 1);
    const mananaTxt = manana.toISOString().slice(0, 10);
    const tareas = [];
    // Personales: del respaldo en la nube de la usuaria.
    try {
      const filas = await leer(env,
        `equia_backups?select=payload&user_id=eq.${sub.user_id}`);
      for (const b of filas[0]?.payload?.tableros || [])
        for (const t of b.tareas || []) tareas.push(t);
    } catch { /* sin respaldo */ }
    // Compartidas de sus salas, solo las asignadas a ella.
    try {
      const membresias = await leer(env,
        `equia_chat_miembros?select=sala&user_id=eq.${sub.user_id}`);
      for (const m of membresias) {
        const tableros = await leer(env,
          `equia_tableros_compartidos?select=tareas&sala=eq.${encodeURIComponent(m.sala)}`);
        for (const b of tableros)
          for (const t of b.tareas || [])
            if (esParaElla(t.r, sub.nombre)) tareas.push(t);
      }
    } catch { /* sin compartidos */ }
    const avisos = resumenFechas(tareas, local.fecha, mananaTxt);
    if (!avisos.length) continue;
    const r = await entregar(env, sub, {
      tipo: 'fechas', titulo: 'Tus tareas en EquIA',
      cuerpo: avisos.slice(0, 3).join(' · ') +
        (avisos.length > 3 ? ` · y ${avisos.length - 3} más` : ''),
      vista: 'inicio', tag: `equia-fechas-${local.fecha}`
    });
    if (r === 'ok') resumen.enviados++;
    else if (r === 'invalida') await borrarSuscripcion(env, sub.endpoint);
  }
  return resumen;
}

async function procesar(env, ahora = new Date()) {
  const eventos = await procesarEventos(env);
  const fechas = await procesarFechas(env, ahora);
  const integraciones = await procesarIntegraciones(env).catch(() => ({ eventos: 0, enviados: 0, errores: 1 }));
  return { eventos, fechas, integraciones };
}


// ---------- suscripción iCal segura (calendario del teléfono) ----------
// GET /calendario/<token>.ics: el token es aleatorio y en la base
// solo vive su hash SHA-256. Se valida suscripción activa y que la
// usuaria siga en la sala. Nunca se incluye video_sala ni enlaces de
// invitadas: la videollamada se abre desde EquIA.
const fechaValidaICS = (f) => typeof f === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(f);
const horaValidaICS = (h) => typeof h === 'string' && /^([01]\d|2[0-3]):[0-5]\d/.test(h)
  ? h.slice(0, 5) : '';
const escaparICS = (v) => String(v || '').replace(/\\/g, '\\\\')
  .replace(/\r?\n/g, '\\n').replace(/;/g, '\\;').replace(/,/g, '\\,');
function doblarICS(linea) {
  const enc = new TextEncoder();
  let salida = '', actual = '';
  for (const ch of linea) {
    if (enc.encode(actual + ch).length > 73) { salida += actual + '\r\n '; actual = ch; }
    else actual += ch;
  }
  return salida + actual;
}
const selloUTCICS = (d) => d.toISOString().replace(/[-:]/g, '').replace(/\.\d{3}Z$/, 'Z');
function desplazamientoZona(fechaUTC, tz) {
  const partes = new Intl.DateTimeFormat('en-US', {
    timeZone: tz, year: 'numeric', month: '2-digit', day: '2-digit',
    hour: '2-digit', minute: '2-digit', second: '2-digit', hourCycle: 'h23'
  }).formatToParts(fechaUTC);
  const v = {};
  for (const p of partes) v[p.type] = Number(p.value);
  return Date.UTC(v.year, v.month - 1, v.day, v.hour, v.minute, v.second)
    - Math.floor(fechaUTC.getTime() / 1000) * 1000;
}
export function localAUTC(fecha, hora, tz) {
  const [a, m, d] = fecha.split('-').map(Number);
  const [hh, mm] = hora.split(':').map(Number);
  const objetivo = Date.UTC(a, m - 1, d, hh, mm);
  let utc = objetivo;
  for (let i = 0; i < 3; i++) {
    try { utc = objetivo - desplazamientoZona(new Date(utc), tz || 'America/Merida'); }
    catch { utc = objetivo - desplazamientoZona(new Date(utc), 'America/Merida'); break; }
  }
  return new Date(utc);
}
const fechaICS = (f) => f.replaceAll('-', '');
function diaSiguiente(fecha) {
  const d = new Date(fecha + 'T12:00:00Z');
  d.setUTCDate(d.getUTCDate() + 1);
  return d.toISOString().slice(0, 10);
}
function enlaceExternoSeguro(v) {
  try {
    const u = new URL(String(v || '').trim());
    if (u.protocol !== 'https:') return '';
    const h = u.hostname.toLowerCase();
    return (h === 'meet.google.com' || h === 'zoom.us' || h.endsWith('.zoom.us')
      || h === 'teams.microsoft.com' || h.endsWith('.teams.microsoft.com')
      || h === 'teams.live.com') ? u.href.slice(0, 500) : '';
  } catch { return ''; }
}
function veventoICS({ uid, titulo, descripcion, lugar, fecha, horaInicio, horaFin,
  url, alarma, tz, actualizada }) {
  const lineas = ['BEGIN:VEVENT', `UID:${uid}@equia.appia`,
    `DTSTAMP:${selloUTCICS(new Date())}`];
  const mod = actualizada && !isNaN(Date.parse(actualizada))
    ? new Date(actualizada) : null;
  if (mod) lineas.push(`LAST-MODIFIED:${selloUTCICS(mod)}`,
    `SEQUENCE:${Math.floor(mod.getTime() / 60000)}`);
  if (horaInicio) {
    lineas.push(`DTSTART:${selloUTCICS(localAUTC(fecha, horaInicio, tz))}`);
    let finFecha = fecha, fin = horaFin;
    if (!fin) {
      const [h, m] = horaInicio.split(':').map(Number);
      fin = `${String((h + 1) % 24).padStart(2, '0')}:${String(m).padStart(2, '0')}`;
      if (h === 23) finFecha = diaSiguiente(fecha);
    } else if (fin <= horaInicio) finFecha = diaSiguiente(fecha);
    lineas.push(`DTEND:${selloUTCICS(localAUTC(finFecha, fin, tz))}`);
  } else {
    lineas.push(`DTSTART;VALUE=DATE:${fechaICS(fecha)}`,
      `DTEND;VALUE=DATE:${fechaICS(diaSiguiente(fecha))}`);
  }
  lineas.push(`SUMMARY:${escaparICS(titulo)}`);
  if (descripcion) lineas.push(`DESCRIPTION:${escaparICS(descripcion)}`);
  if (lugar) lineas.push(`LOCATION:${escaparICS(lugar)}`);
  if (url) lineas.push(`URL:${url}`);
  if (alarma) lineas.push('BEGIN:VALARM', 'ACTION:DISPLAY',
    `DESCRIPTION:${escaparICS(titulo)}`, `TRIGGER:${alarma}`, 'END:VALARM');
  lineas.push('END:VEVENT');
  return lineas;
}
export function generarICSCalendario({ suscripcion, eventos = [], respaldo = {},
  tablerosCompartidos = [], nombreUsuaria = '', appUrl = 'https://app-equia.pages.dev' }) {
  const tz = suscripcion.zona_horaria || 'America/Merida';
  const items = [];
  const desde = new Date(Date.now() - 366 * 864e5).toISOString().slice(0, 10);
  const hasta = new Date(Date.now() + 731 * 864e5).toISOString().slice(0, 10);
  const enRango = (f) => fechaValidaICS(f) && f >= desde && f <= hasta;
  if (suscripcion.incluir_equipo) {
    for (const e of eventos) {
      if (!enRango(e.fecha)) continue;
      const enlace = enlaceExternoSeguro(e.enlace_reunion);
      const invitadas = Array.isArray(e.invitadas)
        ? e.invitadas.map((i) => i?.nombre || i?.correo).filter(Boolean) : [];
      items.push(veventoICS({
        uid: `evento-${e.id}`,
        titulo: `${e.es_reunion ? 'Reunión · ' : ''}${e.titulo || 'Evento'}`,
        descripcion: [e.descripcion || '',
          e.video_sala ? 'Videollamada dentro de EquIA: abre la app y entra desde Reuniones.' : '',
          enlace ? `Reunión externa: ${enlace}` : '',
          invitadas.length ? `Invitadas: ${invitadas.join(', ')}` : '',
          'Creado desde EquIA'].filter(Boolean).join('\n'),
        lugar: e.lugar || enlace, fecha: e.fecha,
        horaInicio: horaValidaICS(e.hora_inicio), horaFin: horaValidaICS(e.hora_fin),
        url: `${appUrl}/?vista=${e.es_reunion ? 'reuniones' : 'calendario'}`,
        alarma: e.hora_inicio ? '-PT15M' : null, tz, actualizada: e.actualizada_en
      }));
    }
  }
  if (suscripcion.incluir_privados) {
    for (const e of respaldo.eventosPrivados || []) {
      if (!enRango(e.fecha)) continue;
      const enlace = enlaceExternoSeguro(e.enlaceReunion);
      items.push(veventoICS({
        uid: `privado-${suscripcion.user_id}-${e.id}`,
        titulo: e.titulo || 'Evento privado',
        descripcion: [e.descripcion || '', enlace ? `Reunión externa: ${enlace}` : '',
          'Evento privado de EquIA'].filter(Boolean).join('\n'),
        lugar: e.lugar || enlace, fecha: e.fecha,
        horaInicio: horaValidaICS(e.horaInicio), horaFin: horaValidaICS(e.horaFin),
        url: `${appUrl}/?vista=calendario`,
        alarma: e.horaInicio ? '-PT15M' : null, tz, actualizada: e.actualizada
      }));
    }
  }
  const estados = ['Por hacer', 'En proceso', 'Atorado', 'Hecho'];
  const agregarTarea = (t, tablero, compartido) => {
    if (!t || !enRango(t.f) || Number(t.e) >= 3 || t.archivada) return;
    items.push(veventoICS({
      uid: `tarea-${compartido ? 'equipo-' : ''}${tablero.id}-${t.id}`,
      titulo: `Tarea · ${t.t || 'Tarea'}`,
      descripcion: [`Tablero: ${tablero.nombre || ''}`,
        t.r ? `Responsable: ${t.r}` : '',
        `Estado: ${estados[Number(t.e)] || 'Por hacer'}`,
        `Prioridad: ${t.p || 'Normal'}`, 'Creada desde EquIA']
        .filter(Boolean).join('\n'),
      fecha: t.f, url: `${appUrl}/?vista=tableros`, alarma: '-P1D', tz
    }));
  };
  if (suscripcion.incluir_tareas) {
    for (const b of respaldo.tableros || [])
      for (const t of b.tareas || []) agregarTarea(t, b, false);
  }
  if (suscripcion.incluir_tareas_equipo) {
    for (const b of tablerosCompartidos) {
      for (const t of b.tareas || []) {
        if (esParaElla(t.r, nombreUsuaria)) agregarTarea(t, b, true);
      }
    }
  }
  return ['BEGIN:VCALENDAR', 'VERSION:2.0', 'PRODID:-//AppIA//EquIA//ES',
    'CALSCALE:GREGORIAN', 'METHOD:PUBLISH', 'X-WR-CALNAME:EquIA',
    `X-WR-TIMEZONE:${tz}`, 'REFRESH-INTERVAL;VALUE=DURATION:PT15M',
    'X-PUBLISHED-TTL:PT15M', ...items.flat(), 'END:VCALENDAR']
    .map(doblarICS).join('\r\n') + '\r\n';
}
async function hashTokenCalendario(token) {
  const buf = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(token));
  return [...new Uint8Array(buf)].map((x) => x.toString(16).padStart(2, '0')).join('');
}
async function servirCalendarioICS(request, env, token) {
  if (!/^[a-f0-9]{32,64}$/.test(token)) return new Response('No encontrado', { status: 404 });
  const hash = await hashTokenCalendario(token);
  const subs = await leer(env,
    'equia_calendario_suscripciones?select=*&token_hash=eq.' + hash
    + '&revocada_en=is.null&limit=1');
  const suscripcion = subs[0];
  if (!suscripcion) return new Response('No encontrado', { status: 404 });
  let nombreUsuaria = '';
  if (suscripcion.sala) {
    const miembros = await leer(env,
      'equia_chat_miembros?select=sala,user_id,nombre&sala=eq.'
      + encodeURIComponent(suscripcion.sala)
      + '&user_id=eq.' + encodeURIComponent(suscripcion.user_id) + '&limit=1');
    if (!miembros.length) return new Response('No encontrado', { status: 404 });
    nombreUsuaria = miembros[0].nombre || '';
  }
  const respaldos = await leer(env,
    'equia_backups?select=payload&user_id=eq.'
    + encodeURIComponent(suscripcion.user_id) + '&limit=1');
  const respaldo = respaldos[0]?.payload || {};
  if (!nombreUsuaria) nombreUsuaria = respaldo.perfil?.nombre || '';
  const desde = new Date(Date.now() - 366 * 864e5).toISOString().slice(0, 10);
  const hasta = new Date(Date.now() + 731 * 864e5).toISOString().slice(0, 10);
  const eventos = suscripcion.incluir_equipo && suscripcion.sala
    ? await leer(env, 'equia_eventos?select=id,titulo,descripcion,fecha,hora_inicio,hora_fin,lugar,enlace_reunion,video_sala,invitadas,es_reunion,actualizada_en&sala=eq.'
      + encodeURIComponent(suscripcion.sala)
      + `&fecha=gte.${desde}&fecha=lte.${hasta}&order=fecha.asc&limit=1000`)
    : [];
  const tablerosCompartidos = suscripcion.incluir_tareas_equipo && suscripcion.sala
    ? await leer(env, 'equia_tableros_compartidos?select=id,nombre,tareas&sala=eq.'
      + encodeURIComponent(suscripcion.sala) + '&limit=200')
    : [];
  const ics = generarICSCalendario({
    suscripcion, eventos, respaldo, tablerosCompartidos, nombreUsuaria,
    appUrl: env.APP_URL || 'https://app-equia.pages.dev'
  });
  await fetch(`${env.SUPABASE_URL}/rest/v1/equia_calendario_suscripciones?id=eq.${suscripcion.id}`, {
    method: 'PATCH', headers: cabeceras(env),
    body: JSON.stringify({ ultimo_acceso_en: new Date().toISOString() })
  }).catch(() => {});
  return new Response(request.method === 'HEAD' ? null : ics, {
    headers: {
      'Content-Type': 'text/calendar; charset=utf-8',
      'Content-Disposition': 'inline; filename="equia-calendario.ics"',
      'Cache-Control': 'private, no-cache, max-age=0, must-revalidate',
      'ETag': '"' + await hashTokenCalendario(ics) + '"',
      'X-Robots-Tag': 'noindex, nofollow'
    }
  });
}


// ---------- integraciones salientes + API entrante + TURN ----------
const jsonRespuesta = (datos, status = 200) => new Response(JSON.stringify(datos), {
  status, headers: { 'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store', 'X-Robots-Tag': 'noindex, nofollow' }
});
function urlWebhookSegura(valor, tipo) {
  try {
    const u = new URL(String(valor || ''));
    if (u.protocol !== 'https:') return false;
    const h = u.hostname.toLowerCase();
    if (h === 'localhost' || h.endsWith('.local') || h.endsWith('.internal')) return false;
    if (/^\d+\.\d+\.\d+\.\d+$/.test(h)) {
      const [a, b] = h.split('.').map(Number);
      if (a === 10 || a === 127 || a === 0 || (a === 169 && b === 254)
        || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168)) return false;
    }
    if (tipo === 'slack') return h === 'hooks.slack.com';
    if (tipo === 'zapier') return h === 'hooks.zapier.com' || h.endsWith('.make.com');
    return true;
  } catch { return false; }
}
async function firmaWebhook(secreto, cuerpo) {
  if (!secreto) return '';
  const clave = await crypto.subtle.importKey('raw',
    new TextEncoder().encode(secreto), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const firma = await crypto.subtle.sign('HMAC', clave, new TextEncoder().encode(cuerpo));
  return 'sha256=' + [...new Uint8Array(firma)]
    .map((x) => x.toString(16).padStart(2, '0')).join('');
}
export async function procesarIntegraciones(env) {
  let eventos;
  try {
    eventos = await leer(env,
      'equia_integracion_eventos?select=*&procesado_en=is.null&intentos=lt.5&order=creada_en.asc&limit=50');
  } catch { return { eventos: 0, enviados: 0, errores: 0 }; }
  const resumen = { eventos: eventos.length, enviados: 0, errores: 0 };
  if (!eventos.length) return resumen;
  const ids = [...new Set(eventos.map((e) => e.integracion_id))];
  const integraciones = await leer(env,
    'equia_integraciones?select=*&id=in.(' + ids.join(',') + ')');
  const porId = new Map(integraciones.map((i) => [i.id, i]));
  for (const ev of eventos) {
    const integracion = porId.get(ev.integracion_id);
    let ok = false, errorTxt = '';
    if (!integracion || !integracion.activa) {
      ok = true; errorTxt = 'Integración pausada o borrada';
    } else if (!urlWebhookSegura(integracion.url, integracion.tipo)) {
      errorTxt = 'URL no permitida';
    } else {
      const payload = { fuente: 'EquIA', sala: ev.sala, tipo: ev.tipo,
        fecha: ev.creada_en, datos: ev.payload || {},
        texto: ev.payload?.texto || `EquIA · ${ev.tipo}` };
      const cuerpo = integracion.tipo === 'slack'
        ? JSON.stringify({ text: payload.texto })
        : JSON.stringify(payload);
      try {
        const headers = { 'Content-Type': 'application/json',
          'User-Agent': 'EquIA-Integraciones/1.0', 'X-Equia-Evento': ev.tipo };
        const firma = await firmaWebhook(integracion.secreto, cuerpo);
        if (firma) headers['X-Equia-Signature'] = firma;
        const r = await fetch(integracion.url, { method: 'POST', headers, body: cuerpo });
        ok = r.status >= 200 && r.status < 300;
        if (!ok) errorTxt = `HTTP ${r.status}`;
      } catch (e) { errorTxt = String(e?.message || e).slice(0, 200); }
    }
    const intentos = Number(ev.intentos || 0) + 1;
    await fetch(`${env.SUPABASE_URL}/rest/v1/equia_integracion_eventos?id=eq.${ev.id}`, {
      method: 'PATCH', headers: cabeceras(env),
      body: JSON.stringify(ok || intentos >= 5
        ? { intentos, procesado_en: new Date().toISOString(), ultimo_error: errorTxt }
        : { intentos, ultimo_error: errorTxt })
    }).catch(() => {});
    if (integracion) {
      await fetch(`${env.SUPABASE_URL}/rest/v1/equia_integraciones?id=eq.${integracion.id}`, {
        method: 'PATCH', headers: cabeceras(env),
        body: JSON.stringify(ok
          ? { ultima_entrega_en: new Date().toISOString(), ultimo_estado: 'Entregado ✓' }
          : { ultimo_estado: 'Error: ' + errorTxt })
      }).catch(() => {});
    }
    if (ok) resumen.enviados++; else resumen.errores++;
  }
  return resumen;
}
async function hashTokenApi(token) {
  const buf = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(token));
  return [...new Uint8Array(buf)].map((x) => x.toString(16).padStart(2, '0')).join('');
}
const textoApi = (v, max) => String(v || '').trim().slice(0, max);
const fechaApi = (v) => /^\d{4}-\d{2}-\d{2}$/.test(String(v || '')) ? String(v) : '';
const horaApi = (v) => /^([01]\d|2[0-3]):[0-5]\d$/.test(String(v || '')) ? String(v) : null;
async function apiEntrante(request, env, recurso) {
  const auth = request.headers.get('Authorization') || '';
  const token = auth.replace(/^Bearer\s+/i, '').trim();
  if (!token.startsWith('equia_') || token.length < 30) {
    return jsonRespuesta({ error: 'Token API requerido' }, 401);
  }
  const hash = await hashTokenApi(token);
  const tokens = await leer(env,
    'equia_api_tokens?select=*&token_hash=eq.' + hash + '&revocado_en=is.null&limit=1');
  const registro = tokens[0];
  if (!registro || (registro.expira_en && new Date(registro.expira_en) <= new Date())) {
    return jsonRespuesta({ error: 'Token API inválido o vencido' }, 401);
  }
  if (!(registro.alcances || []).includes(recurso)) {
    return jsonRespuesta({ error: 'El token no tiene alcance para ' + recurso }, 403);
  }
  let datos;
  try { datos = await request.json(); } catch {
    return jsonRespuesta({ error: 'JSON inválido' }, 400);
  }
  const ahora = new Date().toISOString();
  let tabla, fila;
  if (recurso === 'acciones') {
    if (!textoApi(datos.titulo, 160)) return jsonRespuesta({ error: 'Falta titulo' }, 400);
    tabla = 'equia_plan_trabajo';
    fila = { sala: registro.sala, titulo: textoApi(datos.titulo, 160),
      descripcion: textoApi(datos.descripcion, 600), app: textoApi(datos.app, 60),
      responsables: textoApi(datos.responsables, 300),
      fecha_inicio: fechaApi(datos.fecha_inicio) || null,
      fecha_limite: fechaApi(datos.fecha_limite) || null,
      estado: ['Por hacer', 'En proceso', 'Atorada', 'Hecha'].includes(datos.estado) ? datos.estado : 'Por hacer',
      prioridad: ['Alta', 'Normal', 'Baja'].includes(datos.prioridad) ? datos.prioridad : 'Normal',
      avance: Math.max(0, Math.min(100, Number(datos.avance) || 0)),
      creado_por: registro.creado_por, autor: 'API · ' + (registro.nombre || 'EquIA'),
      actualizada_por: registro.creado_por, actualizada_en: ahora };
  } else if (recurso === 'eventos') {
    if (!textoApi(datos.titulo, 120) || !fechaApi(datos.fecha)) {
      return jsonRespuesta({ error: 'Faltan titulo o fecha YYYY-MM-DD' }, 400);
    }
    tabla = 'equia_eventos';
    fila = { sala: registro.sala, titulo: textoApi(datos.titulo, 120),
      descripcion: textoApi(datos.descripcion, 600), fecha: fechaApi(datos.fecha),
      hora_inicio: horaApi(datos.hora_inicio), hora_fin: horaApi(datos.hora_fin),
      lugar: textoApi(datos.lugar, 160), enlace_reunion: enlaceExternoSeguro(datos.enlace_reunion),
      invitadas: [], es_reunion: datos.es_reunion === true, video_sala: '',
      creado_por: registro.creado_por, autor: 'API · ' + (registro.nombre || 'EquIA'),
      actualizada_por: registro.creado_por, actualizada_en: ahora };
  } else if (recurso === 'ventas') {
    const monto = Number(datos.monto), cantidad = Math.round(Number(datos.cantidad) || 1);
    if (!textoApi(datos.app, 60) || !fechaApi(datos.fecha)
      || !Number.isFinite(monto) || monto < 0 || cantidad < 1 || cantidad > 999) {
      return jsonRespuesta({ error: 'Faltan app, fecha o monto válido' }, 400);
    }
    tabla = 'equia_ventas';
    fila = { sala: registro.sala, app: textoApi(datos.app, 60),
      plan: textoApi(datos.plan, 80), cliente: textoApi(datos.cliente, 160),
      monto, cantidad, fecha: fechaApi(datos.fecha),
      persona: textoApi(datos.persona, 120), canal: textoApi(datos.canal, 80),
      estado: ['Pagada', 'Pendiente', 'Cancelada'].includes(datos.estado) ? datos.estado : 'Pagada',
      nota: textoApi(datos.nota, 600), creado_por: registro.creado_por,
      autor: 'API · ' + (registro.nombre || 'EquIA'),
      actualizada_por: registro.creado_por, actualizada_en: ahora };
  } else return jsonRespuesta({ error: 'Recurso no encontrado' }, 404);
  const r = await fetch(`${env.SUPABASE_URL}/rest/v1/${tabla}`, {
    method: 'POST', headers: cabeceras(env, { Prefer: 'return=representation' }),
    body: JSON.stringify(fila)
  });
  if (!r.ok) return jsonRespuesta({ error: 'No se pudo crear el registro' }, 502);
  const creado = (await r.json())[0] || {};
  await fetch(`${env.SUPABASE_URL}/rest/v1/equia_api_tokens?id=eq.${registro.id}`, {
    method: 'PATCH', headers: cabeceras(env),
    body: JSON.stringify({ ultimo_uso_en: ahora })
  }).catch(() => {});
  return jsonRespuesta({ ok: true, recurso, id: creado.id || null }, 201);
}
async function credencialesTurn(request, env) {
  // TURN gratis opcional: credenciales de una cuenta gratuita
  // (Metered/Open Relay u otro coturn) guardadas como secrets/vars
  // del Worker. Nunca se incrustan credenciales públicas vencidas.
  const urls = String(env.TURN_URLS || '').split(',').map((x) => x.trim()).filter(Boolean);
  if (!urls.length || !env.TURN_USERNAME || !env.TURN_CREDENTIAL) {
    return jsonRespuesta({ iceServers: [], turn: false });
  }
  let autorizado = false;
  const auth = request.headers.get('Authorization') || '';
  if (auth.startsWith('Bearer ')) {
    try {
      const r = await fetch(`${env.SUPABASE_URL}/auth/v1/user`, {
        headers: { apikey: env.SUPABASE_SERVICE_KEY, Authorization: auth }
      });
      autorizado = r.ok;
    } catch { autorizado = false; }
  }
  if (!autorizado) {
    try {
      const datos = await request.clone().json();
      const token = String(datos.invitada || '');
      if (/^[a-f0-9]{32,64}$/.test(token)) {
        const hash = await hashTokenApi(token);
        const invitadas = await leer(env,
          'equia_invitados_video?select=id,expira_en,revocada_en&token_hash=eq.'
          + hash + '&revocada_en=is.null&limit=1');
        autorizado = !!invitadas[0]
          && new Date(invitadas[0].expira_en) > new Date();
      }
    } catch { autorizado = false; }
  }
  if (!autorizado) return jsonRespuesta({ error: 'No autorizado' }, 401);
  return jsonRespuesta({ turn: true, iceServers: [{
    urls, username: env.TURN_USERNAME, credential: env.TURN_CREDENTIAL
  }] });
}

export default {
  async scheduled(event, env, ctx) {
    ctx.waitUntil(procesar(env).then(
      (r) => console.log('push equia', JSON.stringify(r)),
      (e) => console.error('push equia error', String(e))));
  },
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === '/salud') {
      return Response.json({ ok: true, servicio: 'equia-push' });
    }
    if (url.pathname === '/turn-credenciales' && request.method === 'POST') {
      try { return await credencialesTurn(request, env); }
      catch { return jsonRespuesta({ iceServers: [], turn: false }); }
    }
    const api = url.pathname.match(/^\/api\/v1\/(acciones|eventos|ventas)$/);
    if (api && request.method === 'POST') {
      try { return await apiEntrante(request, env, api[1]); }
      catch (e) {
        console.error('api equia error', String(e));
        return jsonRespuesta({ error: 'No se pudo procesar la API' }, 503);
      }
    }
    const cal = url.pathname.match(/^\/calendario\/([a-f0-9]{32,64})\.ics$/);
    if (cal && (request.method === 'GET' || request.method === 'HEAD')) {
      try { return await servirCalendarioICS(request, env, cal[1]); }
      catch (e) {
        console.error('calendario equia error', String(e));
        return new Response('No se pudo generar el calendario', { status: 503 });
      }
    }
    return new Response('EquIA · notificaciones', { status: 404 });
  }
};
