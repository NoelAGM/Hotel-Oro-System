import { createClient } from "npm:@supabase/supabase-js@2.120.0";

const SITE_ORIGIN = "https://noelagm.github.io";
const cors = {
  "Access-Control-Allow-Origin": SITE_ORIGIN,
  "Access-Control-Allow-Headers": "apikey, authorization, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Cache-Control": "no-store",
  "Vary": "Origin",
};
const reply = (status: number, message?: string) =>
  Response.json(message ? { message } : { ok: true }, { status, headers: cors });
function key(name: string, legacy: string) {
  const values = Deno.env.get(name);
  return (values ? JSON.parse(values).default : null) || Deno.env.get(legacy);
}

Deno.serve(async (request: Request) => {
  if (request.headers.get("Origin") !== SITE_ORIGIN) return new Response(null, { status: 403 });
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });
  if (request.method !== "POST") return reply(405, "Use the Hotel ORO sign-in form.");
  let input: Record<string, unknown>;
  try {
    if (Number(request.headers.get("Content-Length")) > 8192) return reply(413, "The request is too large.");
    const raw = await request.text();
    if (raw.length > 8192) return reply(413, "The request is too large.");
    input = JSON.parse(raw);
  } catch { return reply(400, "Check the form and try again."); }

  const bearer = request.headers.get("Authorization")?.match(/^Bearer (.+)$/i)?.[1];
  const url = Deno.env.get("SUPABASE_URL");
  const secret = key("SUPABASE_SECRET_KEYS", "SUPABASE_SERVICE_ROLE_KEY");
  const publicKey = key("SUPABASE_PUBLISHABLE_KEYS", "SUPABASE_ANON_KEY");
  if (!bearer || !url || !secret || !publicKey) return reply(401, "Sign in with the owner account.");
  const options = { auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false } };
  const userClient = createClient(url, publicKey, {
    ...options,
    global: { headers: { Authorization: "Bearer " + bearer } },
  });
  const service = createClient(url, secret, options);
  const { data: sessionData, error: sessionError } = await userClient.auth.getUser(bearer);
  const ownerId = sessionData.user?.id;
  if (sessionError || !ownerId) return reply(401, "Sign in again to manage team access.");
  const owner = await service.rpc("oro_service_owner", { p_user_id: ownerId });
  if (owner.error || owner.data !== true) return reply(403, "Only the owner can manage team access.");

  const action = input.action;
  if (action === "create") {
    const role = input.role;
    const password = input.password;
    if (typeof password !== "string" || new TextEncoder().encode(password).length > 72 || password.length < 12) {
      return reply(400, "Use a password between 12 and 72 bytes long.");
    }
    if (!["admin_hours","administrator","viewer","employee_hours"].includes(String(role))) return reply(400, "Select a valid role.");
    const employeeId = typeof input.employee_id === "string" && input.employee_id ? input.employee_id : null;
    if (role !== "viewer" && !employeeId) return reply(400, "Select an employee profile.");
    const snapshot = await userClient.rpc("oro_owner_state");
    if (snapshot.error) return reply(401, "Sign in again with the owner account.");
    const person = employeeId ? snapshot.data?.state?.people?.find((entry: { id?: string; active?: boolean; code?: string; loginEmail?: string; loginUsername?: string; loginPhone?: string }) => entry.id === employeeId) : null;
    if (employeeId && (!person?.active || !/^[0-9]+$/.test(String(person.code)))) return reply(400, "Choose an active employee profile with a numeric code.");
    const supplied = typeof input.email === "string" ? input.email.trim().toLowerCase() : "";
    const username = role === "viewer" && typeof input.username === "string" ? input.username.trim().toLowerCase() : "";
    const phone = role === "viewer" && typeof input.phone === "string" ? input.phone.trim() : "";
    if (username && !/^[a-z][a-z0-9._-]{2,31}$/.test(username)) return reply(400, "Use a username with 3–32 letters, numbers, dots, dashes, or underscores.");
    if (phone && (!/^[+()\d\s.-]{7,24}$/.test(phone) || phone.replace(/\D/g, "").length < 7 || phone.replace(/\D/g, "").length > 15)) return reply(400, "Enter a phone number with 7–15 digits.");
    if (role === "viewer" && !person && !supplied && !username && !phone) return reply(400, "Enter a username, phone, or email for this Viewer.");
    const email = role === "employee_hours" ? `oro-empleado-${person.code}@staff.hoteloro.invalid` :
      supplied || person?.loginEmail || `oro-staff-${crypto.randomUUID()}@staff.hoteloro.invalid`;
    if (email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return reply(400, "Enter a valid email address.");

    const created = await service.auth.admin.createUser({
      email, password, email_confirm: true, user_metadata: { oro_role: role },
    });
    const userId = created.data.user?.id;
    if (created.error || !userId) {
      if (["email_exists", "user_already_exists"].includes(created.error?.code ?? "")) {
        return reply(409, role === "employee_hours"
          ? "This employee code already has an account. Look it up under Team accounts."
          : "This email is already registered. Use a different email or review existing accounts.");
      }
      console.error("Account creation failed", { code: created.error?.code, status: created.error?.status });
      if (created.error && created.error.status && created.error.status < 500) {
        return reply(400, "Could not create the account. Check the email or code and try a different password.");
      }
      return reply(503, "The account service did not respond. Try again in a few minutes.");
    }
    const registered = await service.rpc("oro_service_register_account_v2", {
      p_owner_id: ownerId, p_user_id: userId, p_role: role, p_employee_id: employeeId,
      p_username: username || null, p_phone: phone || null,
    });
    if (!registered.error && registered.data === true) return reply(200);
    if (registered.error) {
      console.error("Account role assignment failed", { code: registered.error.code });
      // A missing response can also mean the permission was saved and the response was lost.
      const current = await service.rpc("oro_service_account_role", { p_owner_id: ownerId, p_user_id: userId });
      if (current.data === role) return reply(200);
      if (current.error) return reply(503, "Could not confirm the new account. Check Team accounts before trying again.");
    }
    const cleanup = await service.auth.admin.deleteUser(userId);
    if (cleanup.error) {
      console.error("Incomplete account cleanup failed", { code: cleanup.error.code });
      return reply(503, "Could not complete the account. Check Team accounts before trying again.");
    }
    if (registered.error) return reply(503, "Could not save the role. Try again in a few minutes.");
    return reply(409, role === "employee_hours"
      ? "The profile changed or already has an account. Check Team accounts."
      : "The profile, username, or phone is already in use. Check Team accounts and try another identifier.");
  }

  if (action === "link") {
    const userId = typeof input.user_id === "string" ? input.user_id : "";
    const employeeId = typeof input.employee_id === "string" ? input.employee_id : "";
    if (!/^[0-9a-f]{8}-[0-9a-f-]{27}$/i.test(userId) || !employeeId) return reply(400, "Select an account and employee profile.");
    const linked = await service.rpc("oro_service_link_account", {
      p_owner_id: ownerId, p_user_id: userId, p_employee_id: employeeId,
    });
    if (linked.error || linked.data !== true) return reply(409, "This profile is unavailable or already linked to an account.");
    return reply(200);
  }

  if (action === "reset" || action === "revoke") {
    const userId = typeof input.user_id === "string" ? input.user_id : "";
    if (!/^[0-9a-f]{8}-[0-9a-f-]{27}$/i.test(userId)) return reply(400, "Select a valid account.");
    const account = await service.rpc("oro_service_account_role", { p_owner_id: ownerId, p_user_id: userId });
    if (account.error || !account.data) return reply(404, "This account is no longer active.");
    if (action === "reset") {
      const password = input.password;
      if (typeof password !== "string" || new TextEncoder().encode(password).length > 72 || password.length < 12) {
        return reply(400, "Use a new password between 12 and 72 bytes long.");
      }
      const changed = await service.auth.admin.updateUserById(userId, { password });
      if (changed.error) return reply(503, "Could not change the password. Try again.");
      const logged = await service.rpc("oro_service_access_audit", {p_owner_id:ownerId,p_actor_id:ownerId,
        p_action:"password_reset",p_user_id:userId,p_detail:{}});
      if (logged.error || logged.data !== true) return reply(503, "Password changed, but the audit entry could not be saved. Review Team accounts before retrying.");
      return reply(200);
    }
    const deleted = await service.auth.admin.deleteUser(userId);
    if (deleted.error) return reply(503, "Could not revoke access. Try again.");
    const logged = await service.rpc("oro_service_access_audit", {p_owner_id:ownerId,p_actor_id:ownerId,
      p_action:"account_revoked",p_user_id:userId,p_detail:{role:account.data}});
    if (logged.error || logged.data !== true) return reply(503, "Access was revoked, but the audit entry could not be saved.");
    return reply(200);
  }
  return reply(400, "The account action is invalid.");
});

