const env = (key: string, fallback = '') => String(Deno.env.get(key) || fallback).trim();
const SUPABASE_URL = env('SUPABASE_URL').replace(/\/+$/, '');
const SERVICE_KEY = env('SUPABASE_SERVICE_ROLE_KEY');
const origins = new Set(env('ALLOWED_ORIGINS', 'http://localhost:5173,http://127.0.0.1:5173').split(',').map((x) => x.trim()).filter(Boolean));
const PAYMENT_OPTIONS = ['Pagar na barbearia'];

const responseHeaders = (origin: string) => ({
  'Access-Control-Allow-Origin': origin,
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type, x-client-info',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
  'Access-Control-Max-Age': '600',
  'Vary': 'Origin',
  'Content-Type': 'application/json',
  'Cache-Control': 'no-store',
});

class RequestError extends Error {
  code: string;
  status: number;
  constructor(code: string, message: string, status = 400) {
    super(message);
    this.code = code;
    this.status = status;
  }
}

const reject = (code: string, message: string, status = 400): never => {
  throw new RequestError(code, message, status);
};

const cleanText = (value: unknown, max: number) =>
  String(value ?? '').normalize('NFC').replace(/[\u0000-\u001f\u007f]/g, ' ').replace(/\s+/g, ' ').trim().slice(0, max);

const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const sha256Hex = async (value: string) => {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(value));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, '0')).join('');
};

async function hmacPhone(phone: string) {
  const secret = env('RATE_LIMIT_HMAC_SECRET');
  if (secret.length < 32) throw new Error('RATE_LIMIT_HMAC_SECRET is missing or too short');
  const key = await crypto.subtle.importKey('raw', new TextEncoder().encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const signature = await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(phone));
  return [...new Uint8Array(signature)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

const headers = (extra: Record<string, string> = {}) => ({
  apikey: SERVICE_KEY,
  Authorization: `Bearer ${SERVICE_KEY}`,
  ...extra,
});

async function verifyHuman(token: string, hostname: string) {
  const secret = env('TURNSTILE_SECRET_KEY');
  if (!secret) throw new Error('TURNSTILE_SECRET_KEY is not configured');
  const body = new URLSearchParams({ secret, response: token });
  const result = await fetch('https://challenges.cloudflare.com/turnstile/v0/siteverify', {
    method: 'POST', headers: { 'Content-Type': 'application/x-www-form-urlencoded' }, body,
    signal: AbortSignal.timeout(8000),
  });
  if (!result.ok) throw new Error('Turnstile verification service unavailable');
  const data = await result.json();
  return data.success === true && data.hostname === hostname;
}

async function claimRateLimit(phone: string) {
  const phoneHash = await hmacPhone(phone);
  const result = await fetch(`${SUPABASE_URL}/rest/v1/rpc/claim_booking_rate_limit`, {
    method: 'POST', headers: headers({ 'Content-Type': 'application/json' }),
    body: JSON.stringify({ p_phone_hash: phoneHash }), signal: AbortSignal.timeout(8000),
  });
  if (!result.ok) throw new Error('Booking rate-limit service unavailable');
  return (await result.json()) === true;
}

async function readSettings() {
  const result = await fetch(`${SUPABASE_URL}/rest/v1/settings?id=eq.1&select=phone,open_hour,close_hour,services,team,salon_phones`, {
    headers: headers(), signal: AbortSignal.timeout(8000),
  });
  if (!result.ok) throw new Error('Booking settings unavailable');
  const rows = await result.json();
  if (!rows[0]) throw new Error('Booking settings row is missing');
  return rows[0];
}

function hoursFor(settings: Record<string, any>, salon: string, day: string) {
  const weekday = new Date(`${day}T00:00:00Z`).getUTCDay();
  const lateDays = salon === 'mercado' && [3, 5, 6].includes(weekday);
  return { open: Number(settings.open_hour), close: Math.max(Number(settings.close_hour), lateDays ? 22 : 0) };
}

async function findByRequestId(requestId: string) {
  const result = await fetch(`${SUPABASE_URL}/rest/v1/bookings?request_id=eq.${requestId}&select=id,notified_at,request_fingerprint`, {
    headers: headers(), signal: AbortSignal.timeout(8000),
  });
  if (!result.ok) return null;
  return (await result.json())[0] || null;
}

async function insertBooking(requestId: string, fingerprint: string, booking: Record<string, unknown>) {
  const result = await fetch(`${SUPABASE_URL}/rest/v1/bookings`, {
    method: 'POST',
    headers: headers({ 'Content-Type': 'application/json', Prefer: 'return=representation' }),
    body: JSON.stringify({ request_id: requestId, request_fingerprint: fingerprint, ...booking }),
    signal: AbortSignal.timeout(10000),
  });
  if (result.ok) return (await result.json())[0];
  const detail = await result.text();
  if (result.status === 409 && /23P01/.test(detail)) reject('slot_taken', 'Esse horário acabou de ser ocupado. Escolhe outro.', 409);
  if (result.status === 409 && /bookings_request_id_uidx/.test(detail)) {
    const existing = await findByRequestId(requestId);
    if (existing?.request_fingerprint === fingerprint) return existing;
    reject('request_changed', 'Os dados mudaram durante o envio. Confere a marcação e tenta novamente.', 409);
  }
  throw new Error(`Booking insert failed (${result.status})`);
}

async function sendNotification(id: string) {
  const token = env('BOOKING_NOTIFY_TOKEN');
  if (token.length < 32) return { notified: false, reason: 'A notificação automática ainda não está configurada.' };
  try {
    const result = await fetch(`${SUPABASE_URL}/functions/v1/notify-booking`, {
      method: 'POST',
      headers: headers({ 'Content-Type': 'application/json', 'x-booking-notify-token': token }),
      body: JSON.stringify({ id }), signal: AbortSignal.timeout(15000),
    });
    const data = await result.json();
    return { notified: data.ok === true, reason: data.ok ? '' : 'Não foi possível enviar o aviso automático.' };
  } catch {
    return { notified: false, reason: 'Não foi possível contactar o serviço de aviso.' };
  }
}

async function handle(req: Request) {
  const origin = req.headers.get('origin') || '';
  if (!origins.has(origin)) return new Response(JSON.stringify({ code: 'origin', message: 'Origem não autorizada.' }), { status: 403, headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } });
  const cors = responseHeaders(origin);
  if (req.method === 'OPTIONS') return new Response(null, { status: 204, headers: cors });
  if (req.method !== 'POST') return new Response(JSON.stringify({ code: 'method', message: 'Método não permitido.' }), { status: 405, headers: cors });
  const contentLength = Number(req.headers.get('content-length') || 0);
  if (contentLength > 12000) return new Response(JSON.stringify({ code: 'payload', message: 'Pedido demasiado grande.' }), { status: 413, headers: cors });

  try {
    if (!SUPABASE_URL || !SERVICE_KEY) throw new Error('Supabase function secrets are missing');
    const rawBody = await req.text();
    if (rawBody.length > 12000) reject('payload', 'Pedido demasiado grande.', 413);
    let input: Record<string, any>;
    try { input = JSON.parse(rawBody); } catch { reject('payload', 'Pedido inválido.'); }
    if (!input || typeof input !== 'object' || Array.isArray(input)) reject('payload', 'Pedido inválido.');
    const requestId = String(input.requestId || '');
    if (!uuidPattern.test(requestId)) reject('request', 'Pedido inválido. Atualiza a página e tenta novamente.');
    const name = cleanText(input.name, 80);
    const phoneDigits = String(input.phone || '').replace(/\D/g, '');
    const phone = `245${phoneDigits}`;
    const salon = String(input.salon || '');
    const professional = cleanText(input.professional, 80);
    const day = String(input.day || '');
    const time = String(input.time || '');
    const address = cleanText(input.address, 80);
    const payment = cleanText(input.payment, 80);
    const serviceIndexes = input.serviceIndexes;
    const token = String(input.captchaToken || '');

    if (name.length < 1 || phoneDigits.length < 7 || phoneDigits.length > 9) reject('input', 'Confere o nome e o número de telefone.');
    if (!['lago', 'mercado'].includes(salon)) reject('input', 'Salão inválido.');
    if (payment && !PAYMENT_OPTIONS.includes(payment)) reject('input', 'Forma de pagamento inválida.');
    if (!Array.isArray(serviceIndexes) || serviceIndexes.length < 1 || serviceIndexes.length > 10 || serviceIndexes.some((n: unknown) => !Number.isInteger(n) || Number(n) < 0) || new Set(serviceIndexes).size !== serviceIndexes.length) reject('input', 'Serviço inválido.');
    if (!/^\d{4}-\d{2}-\d{2}$/.test(day) || !/^\d{2}:\d{2}$/.test(time)) reject('input', 'Data ou hora inválida.');
    if (!token || token.length > 2048) reject('captcha', 'Faz novamente a verificação anti-robôs.', 400);

    const originHost = new URL(origin).hostname;
    if (!await verifyHuman(token, originHost)) reject('captcha', 'A verificação anti-robôs expirou ou falhou. Tenta novamente.', 400);
    if (!await claimRateLimit(phone)) reject('rate_limit', 'Atingiste o limite temporário de pedidos. Tenta novamente mais tarde.', 429);

    const settings = await readSettings();
    const services = Array.isArray(settings.services) ? settings.services : [];
    const chosen = serviceIndexes.map((index: number) => services[index]);
    if (chosen.some((service: any) => !service || typeof service.n !== 'string')) reject('input', 'Um dos serviços já não está disponível. Atualiza a página.');
    if (chosen.some((service: any) => !Number.isInteger(Number(service.d || 30)) || Number(service.d || 30) < 5 || Number(service.d || 30) > 480)) reject('input', 'Duração do serviço inválida.');
    const homeServices = chosen.filter((service: any) => Boolean(service.dom));
    if (homeServices.length > 1 || (homeServices.length === 1 && address.length < 4)) reject('input', 'Confere a morada para o serviço ao domicílio.');

    const team = Array.isArray(settings.team) ? settings.team : [];
    const salonTeam = team.filter((person: any) => !person.salon || person.salon === salon);
    const validProfessionals = salonTeam.length ? salonTeam.map((person: any) => String(person.id)) : [`geral-${salon}`];
    if (!validProfessionals.includes(professional)) reject('input', 'Profissional inválido para este salão.');

    const dayDate = new Date(`${day}T00:00:00Z`);
    if (!Number.isFinite(dayDate.getTime()) || dayDate.toISOString().slice(0, 10) !== day) reject('input', 'Data inválida.');
    const today = new Date();
    const lastDay = new Date(Date.UTC(today.getUTCFullYear(), today.getUTCMonth(), today.getUTCDate() + 20));
    if (day < today.toISOString().slice(0, 10) || day > lastDay.toISOString().slice(0, 10)) reject('input', 'A data escolhida está fora do período de marcação.');
    const [hour, minute] = time.split(':').map(Number);
    if (hour > 23 || minute > 59 || minute % 30 !== 0) reject('input', 'Hora inválida.');

    const duration = chosen.reduce((sum: number, service: any) => sum + Number(service.d || 30), 0);
    if (duration > 480) reject('input', 'A duração total excede o limite de marcação.');
    const start = new Date(`${day}T${time}:00Z`);
    if (start.getTime() <= Date.now()) reject('input', 'Escolhe uma hora futura.');
    const hours = hoursFor(settings, salon, day);
    const startMinute = hour * 60 + minute;
    if (startMinute < hours.open * 60 || startMinute + duration > hours.close * 60) reject('input', 'A marcação está fora do horário de funcionamento.');

    const serviceNames = chosen.map((service: any) => service.dom ? `Ao domicílio: ${cleanText(service.n, 120)}` : cleanText(service.n, 120));
    const serviceText = `${serviceNames.join(' + ')}${homeServices.length ? ` — Morada: ${address}` : ''}`;
    if (serviceText.length > 300) reject('input', 'A descrição da marcação é demasiado longa.');
    const price = chosen.every((service: any) => service.p !== null && service.p !== undefined && service.p !== '')
      ? chosen.reduce((sum: number, service: any) => {
        const value = Number(service.p);
        if (!Number.isFinite(value) || value < 0 || value > 100000000) reject('input', 'Preço inválido.');
        return sum + value;
      }, 0)
      : null;

    const bookingData = {
      salon,
      service: serviceText,
      professional,
      starts_at: `${day}T${time}:00`,
      ends_at: new Date(start.getTime() + duration * 60000).toISOString().replace(/\.\d{3}Z$/, ''),
      name,
      phone: `+245 ${phoneDigits}`,
      price,
      payment: payment || 'Pagar na barbearia',
      status: 'pendente',
      notified_at: null,
    };
    const fingerprint = await sha256Hex(JSON.stringify(bookingData));
    const booking = await insertBooking(requestId, fingerprint, bookingData);
    if (!booking?.id) throw new Error('Booking insert did not return a row');
    const notification = await sendNotification(booking.id);
    return new Response(JSON.stringify({ ok: true, id: booking.id, ...notification }), { status: 200, headers: cors });
  } catch (error) {
    if (error instanceof RequestError) {
      return new Response(JSON.stringify({ code: error.code, message: error.message }), { status: error.status, headers: cors });
    }
    console.error('create-booking failed');
    return new Response(JSON.stringify({ code: 'server', message: 'Não foi possível concluir o pedido agora.' }), { status: 500, headers: cors });
  }
}

Deno.serve(handle);
