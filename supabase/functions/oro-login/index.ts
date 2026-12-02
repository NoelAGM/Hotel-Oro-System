import { createClient } from "npm:@supabase/supabase-js@2.120.0";

const origin = "https://noelagm.github.io";
const cors = {
  "Access-Control-Allow-Origin": origin,
  "Access-Control-Allow-Headers": "apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Cache-Control": "no-store",
  "Vary": "Origin",
};
const reply = (status: number, body: Record<string, unknown>) => Response.json(body, {status, headers:cors});
function key(name: string, legacy: string) {
  const values = Deno.env.get(name);
  return (values ? JSON.parse(values).default : null) || Deno.env.get(legacy);
}

Deno.serve(async request => {
  if (request.headers.get("Origin") !== origin) return new Response(null, {status:403});
  if (request.method === "OPTIONS") return new Response(null, {status:204,headers:cors});
  if (request.method !== "POST") return reply(405,{message:"Use the Hotel ORO sign-in form."});
  const failure = {message:"Check your sign-in details and try again."};
  try {
    if (Number(request.headers.get("Content-Length")) > 2048) return reply(413,failure);
    const raw = await request.text();
    if (raw.length > 2048) return reply(413,failure);
    const input = JSON.parse(raw);
    const identity = typeof input.identity === "string" ? input.identity.trim() : "";
    const password = input.password;
    if (!identity || identity.length > 254 || typeof password !== "string" || password.length > 72 || !password) return reply(400,failure);
    const url = Deno.env.get("SUPABASE_URL");
    const secret = key("SUPABASE_SECRET_KEYS","SUPABASE_SERVICE_ROLE_KEY");
    const publicKey = key("SUPABASE_PUBLISHABLE_KEYS","SUPABASE_ANON_KEY");
    if (!url || !secret || !publicKey) return reply(503,{message:"Sign-in is unavailable. Try again shortly."});
    const options = {auth:{autoRefreshToken:false,persistSession:false,detectSessionInUrl:false}};
    const service = createClient(url,secret,options);
    const resolved = await service.rpc("oro_service_login_email",{p_identity:identity});
    if (resolved.error) return reply(503,{message:"Sign-in is unavailable. Try again shortly."});
    const email = resolved.data || (identity.includes("@") ? identity.toLowerCase() : "");
    if (!email) return reply(401,failure);
    const publicClient = createClient(url,publicKey,options);
    const signed = await publicClient.auth.signInWithPassword({email,password});
    if (signed.error || !signed.data.session) return reply(401,failure);
    return reply(200,{access_token:signed.data.session.access_token,refresh_token:signed.data.session.refresh_token});
  } catch {
    return reply(400,failure);
  }
});
