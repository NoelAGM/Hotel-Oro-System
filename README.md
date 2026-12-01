# Hotel ORO

Portal en vivo para inventario, empleados, horarios, horas y transacciones.

## Usar

Abre https://noelagm.github.io/Hotel-Oro-System/ e inicia sesión con tu cuenta principal.

- **Turno predeterminado:** 7:00 a. m.–3:30 p. m. con 30 minutos de descanso.
- **Perfiles:** APS y WILL con sus códigos numéricos.
- **Administrador:** solo puede consultar y modificar horarios y horas trabajadas.
- **Empleado:** entra con su código y su contraseña; solo consulta sus propios horarios y horas.
- **Enlace compartido:** vista pública de solo lectura con búsqueda por nombre. El dueño puede desactivar el enlace.
- **Inventario:** productos, entradas, salidas, préstamos, devoluciones e historial.
- **Guardado:** los registros de producción están en Supabase. El HTML público solo contiene el código del portal y una clave publicable del proyecto; no contiene credenciales de administración.

## Desplegar los cambios

GitHub Pages sirve el archivo `index.html`. Las migraciones SQL y las funciones de Supabase están en `supabase/` para mantener y desplegar la infraestructura. Las cuentas se crean dentro del portal. No subas contraseñas, claves secretas, respaldos ni hojas con información de empleados a este repositorio público.

## Importación del reloj

La importación de asistencia está pendiente de un ejemplo real de Excel del reloj. El formato, sus columnas y las reglas de entrada, salida y descansos se adaptarán después de revisar ese archivo.

