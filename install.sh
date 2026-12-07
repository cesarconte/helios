#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="$HOME/.local/bin"
ICON_DIR="$HOME/.local/share/icons/hicolor/scalable/apps"
APP_DIR="$HOME/.local/share/applications"
CONFIG_DIR="$HOME/.config/helios"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/helios"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/helios"

INSTALL_CONFIG=0
FORCE=0

for arg in "$@"; do
    case "$arg" in
        --with-config) INSTALL_CONFIG=1 ;;
        --force)       FORCE=1 ;;
        -h|--help)
            cat << 'EOF'
Uso: ./install.sh [opción]
  (sin opciones)  Instala el lanzador 'helios', icono y .desktop (e instala ~/.config/helios si aún no existe)
  --with-config   Fuerza la actualización de la configuración en ~/.config/helios
  --force         Sobrescribe autosub.lua si ya existiera (por defecto se conserva para no perder credenciales locales)
EOF
            exit 0
            ;;
        *)
            echo "Opción desconocida: $arg" >&2
            exit 1
            ;;
    esac
done

PICTURES_DIR="$(command -v xdg-user-dir >/dev/null 2>&1 && xdg-user-dir PICTURES 2>/dev/null || true)"
PICTURES_DIR="${PICTURES_DIR:-$HOME/Pictures}"

mkdir -p "$BIN_DIR" "$ICON_DIR" "$APP_DIR" "$STATE_DIR/watch_later" "$CACHE_DIR" "$PICTURES_DIR/helios"

install -m 0755 "$REPO_DIR/bin/helios" "$BIN_DIR/helios"
install -m 0644 "$REPO_DIR/desktop/helios.svg" "$ICON_DIR/helios.svg"
sed -e "s|^Exec=helios |Exec=$BIN_DIR/helios |" -e "s|^Icon=helios$|Icon=$ICON_DIR/helios.svg|" "$REPO_DIR/desktop/helios.desktop" > "$APP_DIR/helios.desktop"
chmod 0644 "$APP_DIR/helios.desktop"

copy_config() {
    local target="$1"
    mkdir -p "$target"
    cp -a "$REPO_DIR/config/helios.conf" "$REPO_DIR/config/input.conf" "$target/"
    cp -a "$REPO_DIR/config/fonts" "$REPO_DIR/config/shaders" "$REPO_DIR/config/script-opts" "$target/"
    mkdir -p "$target/scripts"
    for item in "$REPO_DIR/config/scripts/"*; do
        local base
        base="$(basename "$item")"
        if [[ "$base" == "autosub.lua" && -f "$target/scripts/autosub.lua" && "$FORCE" -eq 0 ]]; then
            echo "Conservando $target/scripts/autosub.lua existente (usa --force para sobrescribir)."
            continue
        fi
        cp -a "$item" "$target/scripts/"
    done
}

if [[ "$INSTALL_CONFIG" -eq 1 || ! -d "$CONFIG_DIR" ]]; then
    copy_config "$CONFIG_DIR"
    echo "Configuración instalada en $CONFIG_DIR"
fi

if command -v make >/dev/null 2>&1 && command -v gcc >/dev/null 2>&1 && command -v pkg-config >/dev/null 2>&1; then
    make -C "$REPO_DIR/src" clean all
    mkdir -p "$CONFIG_DIR/scripts"
    install -m 0755 "$REPO_DIR/src/helios-mpris.so" "$CONFIG_DIR/scripts/helios-mpris.so"
    make -C "$REPO_DIR/src" clean
    echo "Plugin MPRIS compilado e instalado en $CONFIG_DIR/scripts/helios-mpris.so"
else
    echo "Aviso: faltan make, gcc o pkg-config; omitiendo compilación de helios-mpris.so." >&2
fi

if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$APP_DIR" >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -f -t "$HOME/.local/share/icons/hicolor" >/dev/null 2>&1 || true
fi

echo "Helios instalado en:"
echo "  Ejecutable:    $BIN_DIR/helios"
echo "  Configuración: $CONFIG_DIR"
echo "  Estado:        $STATE_DIR"
echo "  Caché:         $CACHE_DIR"
echo "  Icono:         $ICON_DIR/helios.svg"
echo "  Lanzador:      $APP_DIR/helios.desktop"
