#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="$HOME/.local/bin"
ICON_DIR="$HOME/.local/share/icons/hicolor/scalable/apps"
APP_DIR="$HOME/.local/share/applications"

MODE="launcher"
FORCE=0

for arg in "$@"; do
    case "$arg" in
        --with-config) MODE="helios-config" ;;
        --mpv)         MODE="mpv-config" ;;
        --force)       FORCE=1 ;;
        -h|--help)
            cat << 'EOF'
Uso: ./install.sh [opción]
  (sin opciones)  Instala el lanzador 'helios', icono y .desktop (usa ~/.config/helios si existe, o ~/.config/mpv)
  --with-config   Además instala la configuración en ~/.config/helios
  --mpv           Además instala la configuración en ~/.config/mpv
  --force         Sobrescribe autosub.lua si ya existiera (por defecto se conserva para no perder tus credenciales locales)
EOF
            exit 0
            ;;
        *)
            echo "Opción desconocida: $arg" >&2
            exit 1
            ;;
    esac
done

mkdir -p "$BIN_DIR" "$ICON_DIR" "$APP_DIR"

install -m 0755 "$REPO_DIR/bin/helios" "$BIN_DIR/helios"
install -m 0644 "$REPO_DIR/desktop/helios.svg" "$ICON_DIR/helios.svg"
sed -e "s|^Exec=helios |Exec=$BIN_DIR/helios |" -e "s|^Icon=helios$|Icon=$ICON_DIR/helios.svg|" "$REPO_DIR/desktop/helios.desktop" > "$APP_DIR/helios.desktop"
chmod 0644 "$APP_DIR/helios.desktop"

copy_config() {
    local target="$1"
    mkdir -p "$target"
    cp -a "$REPO_DIR/config/mpv.conf" "$REPO_DIR/config/input.conf" "$target/"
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

if [[ "$MODE" == "helios-config" ]]; then
    copy_config "$HOME/.config/helios"
    echo "Configuración instalada en $HOME/.config/helios"
elif [[ "$MODE" == "mpv-config" ]]; then
    copy_config "$HOME/.config/mpv"
    echo "Configuración instalada en $HOME/.config/mpv"
fi

if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$APP_DIR" >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -f -t "$HOME/.local/share/icons/hicolor" >/dev/null 2>&1 || true
fi
if command -v kbuildsycoca6 >/dev/null 2>&1; then
    kbuildsycoca6 --noincremental >/dev/null 2>&1 || true
fi

echo "Helios instalado en:"
echo "  Ejecutable: $BIN_DIR/helios"
echo "  Icono:      $ICON_DIR/helios.svg"
echo "  Lanzador:   $APP_DIR/helios.desktop"
