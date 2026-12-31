// EquIA — Worker de notificaciones push (app cerrada).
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
  return { eventos, fechas };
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
    return new Response('EquIA · notificaciones', { status: 404 });
  }
};
