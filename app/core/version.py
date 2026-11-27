"""
SHA del commit desplegado -- ver GET /version en app/main.py.

¿Por qué un archivo y no una variable de entorno? Por simplicidad: el
workflow (.github/workflows/main.yml, paso "Prepare deployment package")
corre `git rev-parse HEAD` ANTES de excluir `.git` del rsync y deja el
resultado en `VERSION`, dentro del mismo paquete que se copia por SCP. Así no
hace falta tocar el .service de systemd ni el .env del servidor para que el
endpoint sepa qué commit quedó corriendo.

En local/desarrollo no existe ese archivo (no lo genera nadie más que el
workflow), así que el endpoint responde "desconocido" en vez de tronar.
"""

from pathlib import Path

_ARCHIVO_VERSION = Path(__file__).resolve().parent.parent.parent / "VERSION"


def obtener_commit_desplegado() -> str:
    try:
        contenido = _ARCHIVO_VERSION.read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        return "desconocido (sin archivo VERSION -- ambiente local o build sin el workflow)"
    return contenido or "desconocido (archivo VERSION vacío)"
