# DCORE-PI3B+ // Alpine Linux + DotCore Bento Launcher (`ext4` Zero-Touch)

Sistema operativo **100% persistente (`ext4`, modo `sys`)** y **cero-configuración manual** basado en **Alpine Linux 3.24 (`aarch64`)** para **Raspberry Pi 3B+**, equipado con:

- **Wayland (`labwc` + GLES2 VSync + tema nativo `DotCoreDark` + `foot`)**
- **Bento Launcher DotCore OS v3.0** sobre WebKitGTK 4.1 pantalla completa (`kiosk-view.py`)
- **Espejo Web en Tiempo Real (SSE `/api/events`)** sincronizado a 60 FPS entre HDMI y móvil/PC
- **Motor TTS Offline (`Piper` / `espeak-ng`)** + barra de comandos por voz
- **Actualizador OTA atómico desde GitHub (`dotcore-ota`)** con snapshots y **Auto-Rollback por Watchdog**

---

## Compilar la imagen `.img.xz` 100% automática en GitHub Actions (Recomendado)

El pipeline [`.github/workflows/build-img.yml`](./.github/workflows/build-img.yml) ejecuta **2 fases blindadas**:
1. **`ci-validate` (en cada push/PR, ~20 s):** verifica saltos de línea Unix `LF`, analiza todos los scripts con `ShellCheck` y corre pruebas integrales de Python, JSON, espejo SSE y rollback OTA.
2. **`build-image` (al pulsar *Run workflow* o crear un tag `v1.0.0`):**
   - Construye `dotcore-os-rpi3bplus.img` con `FAT32 (DCORE_BOOT)` + `ext4 (DCORE_ROOT)` e inyecta todo el sistema en `chroot` ARM64 (`mkinitfs` con `ext4`/`mmc`/`usb` para el kernel invitado real).
   - Ejecuta **`verify-img.sh` (8 auditorías sobre la imagen terminada):** firma MBR `0x55AA`, `fsck.vfat`, `e2fsck`, presencia de firmware/DTB/VC4/kernel, módulo `ext4` dentro de `initramfs-rpi`, coincidencia exacta de `UUID`, compilación Python y servicios OpenRC activos.
   - Comprime con `xz` multihilo, calcula `SHA-256`, genera el manifiesto `rpi-imager-custom.json` y (opcionalmente) publica un **GitHub Release** listo para descargar.

### Secretos opcionales de GitHub (`Settings` → `Secrets and variables` → `Actions`)
Todos son opcionales; nunca se imprimen en logs ni quedan expuestos en el código:

| Secreto | Uso dentro de la imagen `.img` | Valor por defecto si se omite |
|---|---|---|
| `WIFI_SSID` | Nombre de tu red Wi-Fi preconfigurada (`0600`) | Solo Ethernet (`eth0` DHCP) |
| `WIFI_PASS` | Contraseña Wi-Fi preconfigurada (`0600`) | — |
| `PI_PASS` | Contraseña del usuario `pi` | `alpine` |
| `ROOT_PASS` | Contraseña de `root` | `alpine` |
| `SSH_PUBLIC_KEY` | Tu clave pública `ssh-ed25519 ...` en `authorized_keys` | Login por contraseña |
| `OTA_TOKEN` | Token GitHub PAT (`Contents: Read`) si el repo OTA es privado | Repo público HTTPS |

### Cómo subirlo a tu GitHub y descargar tu `.img.xz`
1. Crea un repositorio vacío en GitHub (privado o público, ej. `https://github.com/TU_USUARIO/dotcore-os.git`).
2. Desde esta carpeta en PowerShell ejecuta:
   ```powershell
   git remote add origin https://github.com/TU_USUARIO/dotcore-os.git
   git push -u origin main
   ```
3. En GitHub abre **Actions** → **DotCore OS CI & RPi3B+ Image Builder** → **Run workflow**.
4. Descarga el artefacto `dotcore-os-rpi3bplus-img` (descomprime el `.zip` de GitHub dejando `dotcore-os-rpi3bplus.img.xz`), ábrelo en **Raspberry Pi Imager** (*Choose OS → Use custom*) o **Rufus**, grábalo en tu microSD/USB y enciende la Raspberry Pi 3B+: **arranca directo al Bento Launcher sin escribir ni un comando**.

---

## Vista previa inmediata en tu PC
```powershell
python launcher/server.py
```
Abre dos pestañas en `http://127.0.0.1:8080` lado a lado para probar la sincronización en vivo (`SYNC // 2`), las animaciones a 60 FPS, el TTS y el panel OTA.
