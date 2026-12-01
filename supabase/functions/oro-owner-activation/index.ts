import { createClient } from "npm:@supabase/supabase-js@2.120.0";

const SITE_ORIGIN = "https://noelagm.github.io";
const cors = {
  "Access-Control-Allow-Origin": SITE_ORIGIN,
  "Access-Control-Allow-Headers": "apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Cache-Control": "no-store",
  "Vary": "Origin",
};

const reply = (status: number, message?: string) => Response.json(
  message ? { message } : { ok: true }, { status, headers: cors }
);

function defaultKey(current: string, legacy: string) {
  const keys = Deno.env.get(current);
  return (keys ? JSON.parse(keys).default : null) || Deno.env.get(legacy);
}

Deno.serve(async (request: Request) => {
  if (request.headers.get("Origin") !== SITE_ORIGIN) return new Response(null, { status: 403 });
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });
  if (request.method !== "POST") return reply(405, "La activación requiere usar el formulario de Hotel ORO.");

  let input;
  try {
    if (Number(request.headers.get("Content-Length")) > 8192) return reply(413, "La solicitud es demasiado grande.");
    const raw = await request.text();
    if (raw.length > 8192) return reply(413, "La solicitud es demasiado grande.");
    input = JSON.parse(raw);
  } catch {
    return reply(400, "Completa el formulario de activación.");
  }

  const { proof, email, password } = input || {};
  if (typeof proof !== "string" || !/^[0-9a-f]{64}$/.test(proof)) return reply(403, "El enlace de activación no está disponible.");
  if (typeof email !== "string" || email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)
      || typeof password !== "string" || new TextEncoder().encode(password).length > 72 || password.length < 12) {
    return reply(400, "Usa un correo válido y una contraseña de 12 a 72 caracteres.");
  }

  const url = Deno.env.get("SUPABASE_URL");
  const secret = defaultKey("SUPABASE_SECRET_KEYS", "SUPABASE_SERVICE_ROLE_KEY");
  const publicKey = defaultKey("SUPABASE_PUBLISHABLE_KEYS", "SUPABASE_ANON_KEY");
  if (!url || !secret || !publicKey) return reply(503, "La activación está temporalmente fuera de servicio.");
  const options = { auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false } };
  const service = createClient(url, secret, options);
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(proof));
  const proofHash = Array.from(new Uint8Array(digest), value => value.toString(16).padStart(2, "0")).join("");
  const lease = crypto.randomUUID();
  const reserved = await service.rpc("oro_reserve_owner_setup", { p_proof_hash: proofHash, p_lease_id: lease });
  if (reserved.error) return reply(503, "La activación está temporalmente fuera de servicio.");
  if (reserved.data !== true) return reply(403, "El enlace de activación ha vencido, ya se usó o está ocupado.");

  let completed = false;
  try {
    const account = email.toLowerCase();
    const created = await service.auth.admin.createUser({ email: account, password, email_confirm: true });
    let userId = created.data?.user?.id;
    if (!userId) {
      // An earlier activation may have created the account before its final request completed.
      const existing = createClient(url, publicKey, options);
      const signedIn = await existing.auth.signInWithPassword({ email: account, password });
      userId = signedIn.data?.user?.id;
    }
    if (!userId) return reply(400, "Revisa el correo y la contraseña. Si ya habías empezado la activación, usa los mismos datos.");
    const result = await service.rpc("oro_finish_owner_setup", { p_lease_id: lease, p_user_id: userId });
    if (result.error || result.data !== true) return reply(503, "No se pudo terminar la activación. Inténtalo otra vez con los mismos datos.");
    completed = true;
    return reply(200);
  } catch {
    return reply(503, "No se pudo terminar la activación. Inténtalo otra vez con los mismos datos.");
  } finally {
    if (!completed) await service.rpc("oro_release_owner_setup", { p_lease_id: lease });
  }
});

