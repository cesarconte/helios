#!/usr/bin/env bash
set -euo pipefail

rm -f \
    "$HOME/.local/bin/helios" \
    "$HOME/.local/share/icons/hicolor/scalable/apps/helios.svg" \
    "$HOME/.local/share/applications/helios.desktop" \
    "$HOME/.config/helios/scripts/helios-mpris.so"

if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$HOME/.local/share/applications" >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -f -t "$HOME/.local/share/icons/hicolor" >/dev/null 2>&1 || true
fi

echo "Lanzador Helios desinstalado (los directorios de configuración ~/.config/helios y ~/.config/mpv no se han tocado)."
