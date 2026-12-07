# Helios

Reproductor multimedia personalizado sobre **mpv** + **Vulkan/Wayland** + **uosc**, con interfaz minimalista estilo Nord, shaders GLSL para escalado/croma, salto interactivo de intros y flujo completo para series, películas y YouTube.

## Características principales

- **Renderizado moderno (`gpu-next` + Vulkan/Wayland)**: aceleración hardware segura (`VA-API`), interpolación `sphinx`, *deband* y mapeo HDR → SDR (`spline` + `perceptual`).
- **Shaders GLSL**: `KrigBilateral` para croma en todo contenido y `FSRCNNX_x2_8-0-4-1` automático para vídeo `< 1080p` (desactivado automáticamente en `4K ≥ 50 fps`).
- **Interfaz `uosc` con estética Nord**: controles limpios, menú contextual completo difuminado, *destellos* nativos en volumen/velocidad/progreso, miniaturas rápidas con `thumbfast` e historial reciente con `memo`.
- **Salto de intros y segmentos (`skip_prompt`)**:
  - Aviso interactivo tipo *Filmin/Netflix* para capítulos de `.mkv` y segmentos de **SponsorBlock** en YouTube (pintados además en la línea de tiempo).
  - Búsqueda rápida por silencio (`y`) o por fundido a negro (`Alt+y`) cuando un archivo no tiene capítulos.
- **Experiencia de uso (`ux_tweaks`, `bookmarks`, `undo_redo`)**:
  - *Hold-to-2x* en `Espacio` (toque corto = pausa, mantener = `2×`).
  - Limpieza automática de `watch_later` al superar el `93%`.
  - Pausa automática al minimizar la ventana (incluido minimizado al dock en Omarchy/Hyprland vía `special:minimized`).
  - Recorte automático de barras negras (`Alt+c`).
  - Presets de audio desde barra o menú: *Original (sin procesado)*, *Normal (downmix estéreo)*, *Modo nocturno (diálogos)* y *Claridad (películas clásicas)*.
  - Marcadores persistentes por vídeo (`M` / `Alt+m`) y deshacer/rehacer saltos (`Ctrl+z` / `Ctrl+y`).
- **Letras estilo karaoke en modo audio (`lyrics.lua`)**: carga automática de `.lrc` local, metadatos incrustados (`LYRICS`/`SYNCEDLYRICS`), caché local y **LRCLIB**, además de búsqueda manual interactiva desde barra o menú (`Alt+L`), guardado en `.lrc` y ajuste de desfase (`Alt+[` / `Alt+]`).
- **Subtítulos automatizados**: descarga con `autosub` (`subliminal`) y sincronización interactiva con `autosubsync` (`alass` / `ffsubsync`).
- **Plugin MPRIS 2.2 nativo (`src/helios-mpris.c`)**: expone `org.mpris.MediaPlayer2.helios` con identidad y acceso directo propios (`Identity="Helios"`, `DesktopEntry="helios"`) y soporte de `Raise` en Hyprland para controles multimedia de Omarchy / Wayland, sin depender de `mpv-mpris`.

## Atajos principales

| Atajo | Acción |
| :--- | :--- |
| `Espacio` (pulsar / mantener) | Pausa / acelerar a `2×` temporalmente |
| `Enter` / `Retroceso` | Saltar / ocultar aviso cuando detecta intro o SponsorBlock |
| `y` / `Alt+y` / `Y` | Salto inteligente (capítulo/silencio) / fundido a negro / +85 s |
| `Alt+c` | Recorte automático de barras negras (`autocrop`) |
| `Alt+n` | Ciclar presets de audio (*Original* / *Normal* / *Nocturno* / *Claridad*) |
| `M` / `Alt+m` | Añadir marcador / abrir menú de marcadores |
| `Alt+l` / `Alt+L` | Mostrar u ocultar letras (audio) / buscar letras en LRCLIB |
| `h` | Historial reciente (`memo`) |
| `Ctrl+z` / `Ctrl+y` | Deshacer / rehacer salto |
| `b` / `n` | Descargar subtítulos (`autosub`) / sincronizar (`autosubsync`) |
| `p` / `c` / `s` / `a` | Lista / Capítulos / Subtítulos / Pistas de audio (`uosc`) |

## Requisitos

- `mpv` (con `libplacebo`, `ffmpeg`, `luajit`)
- `gcc`, `make`, `pkg-config` y `glib2` (para compilar el plugin nativo `helios-mpris.so`)
- `yt-dlp` y `deno` (para YouTube)
- Opcionales: `subliminal` (`autosub`), `alass` y `ffsubsync` (`autosubsync`), `trash-cli` (papelera en `uosc`), `curl` (SponsorBlock y letras LRCLIB), `busctl` (systemd, para *Mostrar en Folio*)

## Instalación

Helios es totalmente independiente de `~/.config/mpv`: usa sus propios directorios `~/.config/helios`, `~/.local/state/helios`, `~/.cache/helios` y `~/Pictures/helios`.

```bash
git clone git@github.com:cesarconte/helios.git
cd helios

# Instala lanzador, icono y ~/.config/helios (si aún no existe)
./install.sh

# Para sobrescribir la configuración en ~/.config/helios (conservando autosub.lua):
./install.sh --with-config
```

Para desinstalar el lanzador y el icono:

```bash
./uninstall.sh
```

## Credenciales privadas (`autosub.lua`)

Este repositorio **no incluye ninguna credencial**. Si usas cuentas de OpenSubtitles o Addic7ed en `autosub.lua`, añádelas únicamente en tu copia local instalada (`~/.config/helios/scripts/autosub.lua` con `chmod 600`) sin subirlas al repositorio.

## Créditos

Este proyecto reúne configuración y scripts propios junto a excelentes proyectos de la comunidad de `mpv`:
- [uosc](https://github.com/tomasklaen/uosc) — interfaz OSC
- [thumbfast](https://github.com/po5/thumbfast) — miniaturas en la línea de tiempo
- [memo](https://github.com/po5/memo) — historial reciente
- [autoload](https://github.com/mpv-player/mpv/blob/master/TOOLS/lua/autoload.lua) — carga automática de listas
- [autosubsync-mpv](https://github.com/joaquintorroba/autosubsync-mpv) — sincronización con `alass` / `ffsubsync`
- [mpv-coverart](https://github.com/CogentRedTester/mpv-coverart) — carátulas en audio
- Shaders `KrigBilateral` y `FSRCNNX` de [igv](https://github.com/igv)
