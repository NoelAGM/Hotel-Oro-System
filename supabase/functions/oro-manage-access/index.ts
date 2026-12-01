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
  if (request.method !== "POST") return reply(405, "Usa el formulario de acceso de Hotel ORO.");
  let input: Record<string, unknown>;
  try {
    if (Number(request.headers.get("Content-Length")) > 8192) return reply(413, "La solicitud es demasiado grande.");
    const raw = await request.text();
    if (raw.length > 8192) return reply(413, "La solicitud es demasiado grande.");
    input = JSON.parse(raw);
  } catch { return reply(400, "Revisa los datos del formulario."); }

  const bearer = request.headers.get("Authorization")?.match(/^Bearer (.+)$/i)?.[1];
  const url = Deno.env.get("SUPABASE_URL");
  const secret = key("SUPABASE_SECRET_KEYS", "SUPABASE_SERVICE_ROLE_KEY");
  const publicKey = key("SUPABASE_PUBLISHABLE_KEYS", "SUPABASE_ANON_KEY");
  if (!bearer || !url || !secret || !publicKey) return reply(401, "Inicia sesión con la cuenta principal.");
  const options = { auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false } };
  const userClient = createClient(url, publicKey, {
    ...options,
    global: { headers: { Authorization: "Bearer " + bearer } },
  });
  const service = createClient(url, secret, options);
  const { data: sessionData, error: sessionError } = await userClient.auth.getUser(bearer);
  const ownerId = sessionData.user?.id;
  if (sessionError || !ownerId) return reply(401, "Vuelve a iniciar sesión para administrar accesos.");
  const owner = await service.rpc("oro_service_owner", { p_user_id: ownerId });
  if (owner.error || owner.data !== true) return reply(403, "Solo la cuenta principal puede administrar accesos.");

  const action = input.action;
  if (action === "create") {
    const role = input.role;
    const password = input.password;
    if (typeof password !== "string" || new TextEncoder().encode(password).length > 72 || password.length < 12) {
      return reply(400, "La contraseña debe tener entre 12 y 72 bytes.");
    }
    let email: string;
    let employeeId: string | null = null;
    let userMetadata: Record<string, string> = { oro_role: String(role) };
    if (role === "admin_hours") {
      if (typeof input.email !== "string" || input.email.length > 254 ||
          !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(input.email)) return reply(400, "Escribe el correo del administrador.");
      email = input.email.trim().toLowerCase();
    } else if (role === "employee_hours") {
      if (typeof input.employee_id !== "string") return reply(400, "Selecciona un perfil de empleado.");
      const snapshot = await userClient.rpc("oro_owner_state");
      if (snapshot.error) return reply(401, "Vuelve a iniciar sesión con la cuenta principal.");
      const person = snapshot.data?.state?.people?.find((entry: { id?: string }) => entry.id === input.employee_id);
      if (!person?.active || !/^[0-9]+$/.test(String(person.code))) return reply(400, "El perfil debe estar activo y tener un código numérico.");
      employeeId = person.id;
      email = `oro-empleado-${person.code}@staff.hoteloro.invalid`;
      userMetadata = { oro_role: "employee_hours" };
    } else return reply(400, "Selecciona un tipo de acceso válido.");

    const created = await service.auth.admin.createUser({ email, password, email_confirm: true, user_metadata: userMetadata });
    const userId = created.data.user?.id;
    if (created.error || !userId) return reply(409, "No se pudo crear el acceso. Comprueba si ya existe y vuelve a intentarlo.");
    const registered = await service.rpc("oro_service_register_account", {
      p_owner_id: ownerId, p_user_id: userId, p_role: role, p_employee_id: employeeId,
    });
    if (registered.error || registered.data !== true) {
      await service.auth.admin.deleteUser(userId);
      return reply(409, role === "employee_hours"
        ? "Ese empleado ya tiene una cuenta o su perfil cambió. Actualiza la página."
        : "No se pudo guardar el permiso de administrador. Actualiza la página.");
    }
    return reply(200);
  }

  if (action === "reset" || action === "revoke") {
    const userId = typeof input.user_id === "string" ? input.user_id : "";
    if (!/^[0-9a-f]{8}-[0-9a-f-]{27}$/i.test(userId)) return reply(400, "Selecciona una cuenta válida.");
    const account = await service.rpc("oro_service_account_role", { p_owner_id: ownerId, p_user_id: userId });
    if (account.error || !account.data) return reply(404, "Esta cuenta ya no está activa.");
    if (action === "reset") {
      const password = input.password;
      if (typeof password !== "string" || new TextEncoder().encode(password).length > 72 || password.length < 12) {
        return reply(400, "La nueva contraseña debe tener entre 12 y 72 bytes.");
      }
      const changed = await service.auth.admin.updateUserById(userId, { password });
      if (changed.error) return reply(503, "No se pudo cambiar la contraseña. Inténtalo otra vez.");
      return reply(200);
    }
    const deleted = await service.auth.admin.deleteUser(userId);
    if (deleted.error) return reply(503, "No se pudo retirar el acceso. Inténtalo otra vez.");
    return reply(200);
  }
  return reply(400, "La acción de acceso no es válida.");
});

