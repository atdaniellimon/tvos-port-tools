#!/usr/bin/env python3
"""Terminal interface for tvOS Port Tools."""

import getpass
import json
import os
import pty
import select
import shutil
import subprocess
import sys
import tempfile
import termios
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent
IOS_CONVERTER = ROOT / "ios2tvos.py"
CONFIG_DIR = Path.home() / ".config" / "tvos-port-tools"
CONFIG_FILE = CONFIG_DIR / "config.json"
KEYCHAIN_SERVICE = "com.tvos-port-tools.steam"
KNOWN_DEPOT = Path.home() / "Documents" / "jsab-port" / "tools" / "DepotDownloader"
KNOWN_JSB_ENGINE = Path.home() / "Documents" / "jsab-port" / "tvos-build" / "convert_tvos.py"

RESET = "\033[0m"
BLUE = "\033[38;5;75m"
CYAN = "\033[36m"
GREEN = "\033[32m"
YELLOW = "\033[33m"
RED = "\033[31m"
DIM = "\033[2m"
COLOR = sys.stdout.isatty()


def paint(value, color):
    return f"{color}{value}{RESET}" if COLOR else value


def clear():
    if sys.stdout.isatty():
        sys.stdout.write("\033[2J\033[H")
        sys.stdout.flush()


def header(subtitle="Preparar un build para Apple TV"):
    clear()
    print(paint("╭────────────────────────────────────────────────────────────╮", BLUE))
    print(paint("│  tvOS Port Tools                                           │", BLUE))
    print(paint("│  " + subtitle[:58].ljust(58) + "│", BLUE))
    print(paint("╰────────────────────────────────────────────────────────────╯", BLUE))
    print()


def pause():
    input("\nEnter para volver al menú…")


def choice(title, options, allow_back=True):
    while True:
        header(title)
        for index, option in enumerate(options, 1):
            print(f"  {paint(str(index), CYAN)}  {option}")
        if allow_back:
            print(f"  {paint('0', CYAN)}  Volver")
        answer = input("\nElige una opción: ").strip()
        if answer == "0" and allow_back:
            return None
        if answer.isdigit() and 1 <= int(answer) <= len(options):
            return int(answer) - 1
        print(paint("Opción no válida.", RED))
        time.sleep(0.7)


def load_config():
    try:
        data = json.loads(CONFIG_FILE.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def save_config(config):
    CONFIG_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(CONFIG_DIR, 0o700)
    CONFIG_FILE.write_text(json.dumps(config, indent=2) + "\n", encoding="utf-8")
    os.chmod(CONFIG_FILE, 0o600)


def normalized_path(raw):
    value = raw.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
        value = value[1:-1]
    return Path(os.path.expandvars(os.path.expanduser(value)))


def prompt_existing_path(prompt, kind):
    while True:
        path = normalized_path(input(prompt))
        matches = (kind == "any" and (path.is_file() or path.is_dir())) or \
                  (kind == "directory" and path.is_dir()) or \
                  (kind == "file" and path.is_file())
        if path.exists() and matches:
            return path.resolve()
        print(paint("No encontré esa ruta o no coincide el tipo de archivo.", RED))


def prompt_output_path(default_name):
    while True:
        raw = input(f"Ruta del IPA de salida [{Path.cwd() / default_name}]: ").strip()
        output = normalized_path(raw) if raw else Path.cwd() / default_name
        if output.suffix.lower() != ".ipa":
            output = output.with_suffix(".ipa")
        if output.exists():
            answer = input(f"{output} ya existe. ¿Reemplazarlo? [s/N]: ").strip().lower()
            if answer not in ("s", "si", "sí", "y", "yes"):
                continue
        output.parent.mkdir(parents=True, exist_ok=True)
        return output.resolve()


def get_bundle_info(app_path, mac=False):
    plist = app_path / ("Contents/Info.plist" if mac else "Info.plist")
    import plistlib
    try:
        with plist.open("rb") as stream:
            data = plistlib.load(stream)
    except (OSError, ValueError) as error:
        raise RuntimeError(f"No pude leer {plist}: {error}") from error
    return data


def check_tvos_sdk():
    result = subprocess.run(
        ["xcrun", "--sdk", "appletvos", "--show-sdk-path"],
        text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    if result.returncode != 0 or not result.stdout.strip():
        raise RuntimeError(
            "No está instalado el SDK de tvOS. Instala Xcode, ábrelo una vez y añade la plataforma tvOS. "
            "Las Command Line Tools solas no incluyen ese SDK."
        )
    return result.stdout.strip()


def package_app_as_ipa(app_path, output_path):
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.unlink(missing_ok=True)
    with tempfile.TemporaryDirectory(prefix="tvos-port-ipa-") as temp:
        payload = Path(temp) / "Payload"
        payload.mkdir()
        shutil.copytree(app_path, payload / app_path.name, symlinks=True)
        result = subprocess.run(
            ["/usr/bin/zip", "-r", "-y", "-1", "-q", str(output_path), "Payload"],
            cwd=temp, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        if result.returncode:
            raise RuntimeError(f"No pude empaquetar el IPA: {result.stderr.strip()}")


def run_logged(command, cwd=None):
    print(paint("\nEjecutando conversión…", CYAN))
    process = subprocess.Popen(command, cwd=cwd, stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT, text=True, bufsize=1)
    assert process.stdout is not None
    for line in process.stdout:
        print(line, end="")
    code = process.wait()
    if code:
        raise RuntimeError(f"El conversor terminó con código {code}.")


def find_mac_engine(app_path, config):
    configured = os.environ.get("TVOS_PORT_MACOS_ENGINE") or config.get("macos_engine")
    if configured:
        candidate = Path(configured).expanduser()
        if candidate.is_file():
            return candidate.resolve()
        raise RuntimeError(f"No existe el motor macOS configurado: {candidate}")

    bundle_id = str(get_bundle_info(app_path, mac=True).get("CFBundleIdentifier", ""))
    name = app_path.name.lower()
    is_jsb = "jsb" in name or "berzerkstudio" in bundle_id.lower()
    if is_jsb and KNOWN_JSB_ENGINE.is_file():
        print(paint("Usaré el motor JSAB que ya existe en Documents/jsab-port.", DIM))
        return KNOWN_JSB_ENGINE
    raise RuntimeError(
        "No hay un motor macOS → tvOS configurado para esta app. El conversor iOS no puede traducir "
        "un .app de macOS. Configura TVOS_PORT_MACOS_ENGINE con un script compatible o crea "
        "macos_engine en ~/.config/tvos-port-tools/config.json. Contrato: script <app> <out.app> <bundle-id>."
    )


def run_mac_engine(engine, app_path, output_app, bundle_id):
    check_tvos_sdk()
    output_app.parent.mkdir(parents=True, exist_ok=True)
    run_logged([sys.executable, str(engine), str(app_path), str(output_app), bundle_id])
    if not output_app.is_dir():
        raise RuntimeError(f"El motor terminó sin crear la app esperada: {output_app}")


def configure_mac_engine(config):
    header("Motor macOS → tvOS")
    current = config.get("macos_engine", "")
    if current:
        print(f"Actual: {current}")
    raw = input("Ruta de script compatible (vacío para quitar): ").strip()
    if raw:
        engine = normalized_path(raw)
        if not engine.is_file():
            raise RuntimeError(f"No existe el motor: {engine}")
        config["macos_engine"] = str(engine.resolve())
    else:
        config.pop("macos_engine", None)
    save_config(config)
    print(paint("Configuración guardada.", GREEN))


def configure_depot_downloader(config):
    header("DepotDownloader")
    current = config.get("depot_downloader", "")
    if current:
        print(f"Actual: {current}")
    raw = input("Ruta del ejecutable (vacío para buscar en PATH): ").strip()
    if raw:
        downloader = normalized_path(raw)
        if not downloader.is_file() or not os.access(downloader, os.X_OK):
            raise RuntimeError(f"No existe o no es ejecutable: {downloader}")
        config["depot_downloader"] = str(downloader.resolve())
    else:
        config.pop("depot_downloader", None)
    save_config(config)
    print(paint("Configuración guardada.", GREEN))


def find_depot_downloader(config):
    configured = os.environ.get("TVOS_PORT_DEPOT_DOWNLOADER") or config.get("depot_downloader")
    candidates = [Path(configured).expanduser()] if configured else []
    in_path = shutil.which("DepotDownloader") or shutil.which("depotdownloader")
    if in_path:
        candidates.append(Path(in_path))
    if KNOWN_DEPOT.is_file():
        candidates.append(KNOWN_DEPOT)
    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate.resolve()
    raise RuntimeError(
        "No encontré DepotDownloader. Instálalo o configura TVOS_PORT_DEPOT_DOWNLOADER "
        "(o depot_downloader en config.json)."
    )


def linked_steam_user(config):
    return str(config.get("steam_username", "")).strip()


def keychain_password(username):
    result = subprocess.run(
        ["/usr/bin/security", "find-generic-password", "-s", KEYCHAIN_SERVICE, "-a", username, "-w"],
        text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    if result.returncode:
        raise RuntimeError("No encontré la contraseña de Steam en el llavero de macOS.")
    return result.stdout.rstrip("\r\n")


def link_steam_account(config):
    header("Vincular cuenta de Steam")
    print("La contraseña se guarda en el llavero de macOS, no en config.json.")
    username = input("Nombre de cuenta de Steam: ").strip()
    if not username:
        raise RuntimeError("Falta el nombre de cuenta.")
    print("security te pedirá la contraseña de forma oculta.")
    result = subprocess.run([
        "/usr/bin/security", "add-generic-password", "-U", "-a", username,
        "-s", KEYCHAIN_SERVICE, "-w",
    ])
    if result.returncode:
        raise RuntimeError("No se pudo guardar la credencial en el llavero.")
    keychain_password(username)
    config["steam_username"] = username
    save_config(config)
    print(paint("Cuenta vinculada al llavero.", GREEN))


def relay_depot_login(command, cwd, password):
    """Run DepotDownloader in a PTY so the saved password never enters argv."""
    master, slave = pty.openpty()
    process = subprocess.Popen(command, cwd=cwd, stdin=slave, stdout=slave, stderr=slave,
                               close_fds=True, start_new_session=True)
    os.close(slave)
    os.set_blocking(master, False)
    tail = ""
    password_sent = False
    guard_requested = False
    try:
        while process.poll() is None:
            ready, _, _ = select.select([master, sys.stdin.fileno()], [], [], 0.15)
            if master in ready:
                try:
                    raw = os.read(master, 8192)
                except OSError:
                    raw = b""
                if raw:
                    text = raw.decode(errors="replace")
                    sys.stdout.write(text)
                    sys.stdout.flush()
                    tail = (tail + text.lower())[-2048:]
                    password_prompt = any(token in tail for token in
                                          ("password:", "password :", "enter password"))
                    if password_prompt and not password_sent:
                        attrs = termios.tcgetattr(master)
                        changed = list(attrs)
                        changed[3] &= ~termios.ECHO
                        termios.tcsetattr(master, termios.TCSANOW, changed)
                        os.write(master, password.encode() + b"\n")
                        termios.tcsetattr(master, termios.TCSANOW, attrs)
                        password_sent = True
                        tail = ""
                    if not guard_requested and any(token in tail for token in
                                                   ("steam guard", "two-factor", "authenticator code")):
                        print("\nSe necesita un código de Steam Guard.")
                        code = getpass.getpass("Código: ")
                        os.write(master, code.encode() + b"\n")
                        guard_requested = True
                        tail = ""
                elif process.poll() is not None:
                    break
            if sys.stdin.fileno() in ready:
                user_input = os.read(sys.stdin.fileno(), 4096)
                if user_input:
                    os.write(master, user_input)
        return_code = process.wait()
        if return_code:
            raise RuntimeError(f"DepotDownloader terminó con código {return_code}.")
    finally:
        os.close(master)


def steam_download(config, app_id):
    downloader = find_depot_downloader(config)
    username = linked_steam_user(config)
    if not username:
        link_steam_account(config)
        username = linked_steam_user(config)
    password = keychain_password(username)
    destination = Path.home() / "Downloads" / "tvOS Port Tools" / "Steam" / app_id
    destination.mkdir(parents=True, exist_ok=True)
    CONFIG_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    depot_state = CONFIG_DIR / "depot"
    depot_state.mkdir(mode=0o700, exist_ok=True)
    os.chmod(depot_state, 0o700)
    command = [str(downloader), "-app", app_id, "-os", "macos", "-dir", str(destination), "-username", username]
    print(paint(f"\nDescargando AppID {app_id} para macOS a {destination}", CYAN))
    old_umask = os.umask(0o077)
    try:
        relay_depot_login(command, str(depot_state), password)
    finally:
        os.umask(old_umask)
    del password
    apps = sorted(path for path in destination.rglob("*.app") if path.is_dir())
    if len(apps) == 1:
        return apps[0]
    if not apps:
        raise RuntimeError(
            f"La descarga terminó, pero no encontré ningún .app dentro de {destination}. "
            "El juego puede usar otro formato o requerir seleccionar sus depots manualmente."
        )
    header("Seleccionar app descargada")
    for index, app in enumerate(apps, 1):
        print(f"  {index}. {app}")
    selected = input("Número de la app: ").strip()
    if not selected.isdigit() or not 1 <= int(selected) <= len(apps):
        raise RuntimeError("Selección inválida.")
    return apps[int(selected) - 1]


def choose_target():
    selected = choice("Destino", [
        "Jailbreak · rootful",
        "Jailbreak · rootless",
        "Sin jailbreak · LiveContainer",
    ])
    if selected is None:
        return None
    names = ("Jailbreak rootful", "Jailbreak rootless", "LiveContainer")
    mode = names[selected]
    persistent_path = ""
    jit_required = False
    if selected in (0, 1):
        print("\nRuta opcional para guardados Steam fuera del contenedor del juego.")
        print("No voy a inventar una ruta rootless: depende del bootstrap y permisos instalados.")
        persistent_path = input("Ruta persistente absoluta en Apple TV (vacío = Application Support): ").strip()
        if persistent_path and not persistent_path.startswith("/"):
            raise RuntimeError("La ruta del Apple TV debe empezar con /.")
    else:
        answer = input("¿El juego requiere JIT en LiveContainer? [s/N]: ").strip().lower()
        jit_required = answer in ("s", "si", "sí", "y", "yes")
        print("JIT se habilita en el host LiveContainer; el IPA no puede activarlo por sí mismo.")
    return mode, persistent_path, jit_required


def run_ios_route(source, output, persistent_path):
    check_tvos_sdk()
    temporary = None
    ipa_source = source
    if source.is_dir():
        info = get_bundle_info(source)
        if info.get("CFBundleSupportedPlatforms") not in (None, ["iPhoneOS"], ["iPhoneSimulator"]):
            raise RuntimeError("La carpeta .app no parece una app iOS.")
        temporary = tempfile.TemporaryDirectory(prefix="tvos-port-source-")
        ipa_source = Path(temporary.name) / "source.ipa"
        package_app_as_ipa(source, ipa_source)
    command = [sys.executable, str(IOS_CONVERTER), str(ipa_source), "--output", str(output)]
    if persistent_path:
        command += ["--steam-save-dir", persistent_path]
    try:
        run_logged(command)
    finally:
        if temporary:
            temporary.cleanup()


def run_mac_route(source_app, output, persistent_path, config):
    get_bundle_info(source_app, mac=True)
    engine = find_mac_engine(source_app, config)
    with tempfile.TemporaryDirectory(prefix="tvos-port-mac-", dir=str(output.parent)) as temp:
        converted_app = Path(temp) / source_app.name
        info = get_bundle_info(source_app, mac=True)
        bundle_id = input(f"Bundle ID [{info.get('CFBundleIdentifier', '')}]: ").strip()
        if not bundle_id:
            bundle_id = str(info.get("CFBundleIdentifier", ""))
        if not bundle_id:
            raise RuntimeError("La app no tiene Bundle ID y no se proporcionó uno.")
        run_mac_engine(engine, source_app, converted_app, bundle_id)
        if persistent_path:
            import plistlib
            plist_path = converted_app / "Info.plist"
            with plist_path.open("rb") as stream:
                plist = plistlib.load(stream)
            plist["SHIMSteamSaveDirectory"] = persistent_path
            with plist_path.open("wb") as stream:
                plistlib.dump(plist, stream)
        package_app_as_ipa(converted_app, output)
    if persistent_path:
        if engine.resolve() == KNOWN_JSB_ENGINE.resolve():
            print(paint("Este motor JSAB conserva su ruta de guardado propia; ignora SHIMSteamSaveDirectory.", YELLOW))
        else:
            print(paint("El motor macOS debe implementar SHIMSteamSaveDirectory para usar esta ruta.", YELLOW))


def workflow(route, config):
    target = choose_target()
    if target is None:
        return
    mode, persistent_path, jit_required = target
    if route == 0:
        header("macOS → tvOS")
        source = prompt_existing_path("Ruta del .app de macOS: ", "directory")
        if not (source / "Contents" / "Info.plist").is_file():
            raise RuntimeError("La ruta no parece un .app de macOS (falta Contents/Info.plist).")
        output = prompt_output_path(source.stem + "-tvOS.ipa")
        run_mac_route(source, output, persistent_path, config)
    elif route == 1:
        header("Apple Silicon + Steam → tvOS")
        app_id = input("Steam AppID (número de la página del juego): ").strip()
        if not app_id.isdigit():
            raise RuntimeError("El AppID debe ser numérico.")
        configured_engine = config.get("macos_engine") or os.environ.get("TVOS_PORT_MACOS_ENGINE")
        engine = Path(configured_engine).expanduser() if configured_engine else None
        if not engine and app_id == "531510" and KNOWN_JSB_ENGINE.is_file():
            engine = KNOWN_JSB_ENGINE
        if not engine or not engine.is_file():
            raise RuntimeError(
                "Antes de descargar, configura un motor macOS → tvOS en TVOS_PORT_MACOS_ENGINE "
                "o ~/.config/tvos-port-tools/config.json."
            )
        check_tvos_sdk()
        source = steam_download(config, app_id)
        output = prompt_output_path(source.stem + "-tvOS.ipa")
        run_mac_route(source, output, persistent_path, config)
    else:
        header("iOS → tvOS")
        source = prompt_existing_path("Ruta del .ipa o .app de iOS: ", "any")
        if source.is_dir():
            info = get_bundle_info(source)
            if info.get("CFBundleSupportedPlatforms") not in (None, ["iPhoneOS"], ["iPhoneSimulator"]):
                raise RuntimeError("La carpeta .app no parece una app iOS.")
        elif source.suffix.lower() != ".ipa":
            raise RuntimeError("El archivo debe terminar en .ipa.")
        output = prompt_output_path(source.stem + "-tvOS.ipa")
        run_ios_route(source, output, persistent_path)
    print(paint(f"\nIPA generado: {output}", GREEN))
    print(paint(f"Destino seleccionado: {mode}", DIM))
    if jit_required:
        print(paint("JIT marcado como requisito; actívalo desde LiveContainer.", YELLOW))


def manage_steam(config):
    action = choice("Cuenta Steam", [
        "Vincular o actualizar cuenta en Llavero",
        "Quitar cuenta vinculada",
    ])
    if action is None:
        return
    if action == 0:
        link_steam_account(config)
    else:
        username = linked_steam_user(config)
        if username:
            subprocess.run(["/usr/bin/security", "delete-generic-password", "-s", KEYCHAIN_SERVICE, "-a", username])
        config.pop("steam_username", None)
        save_config(config)
        print(paint("Cuenta desvinculada.", GREEN))
    pause()


def main():
    if not sys.stdin.isatty():
        print("tvOS Port Tools necesita una terminal interactiva.", file=sys.stderr)
        return 2
    config = load_config()
    while True:
        username = linked_steam_user(config)
        steam_label = f"Steam vinculado: {username}" if username else "Steam sin vincular"
        selected = choice("Elige el origen", [
            "macOS .app → tvOS .ipa",
            "Apple Silicon + Steam → tvOS .ipa",
            "iOS .ipa / .app → tvOS .ipa",
            f"Cuenta Steam · {steam_label}",
            "Configurar motor macOS / DepotDownloader",
            "Salir",
        ], allow_back=False)
        if selected == 5:
            return 0
        try:
            if selected == 3:
                manage_steam(config)
            elif selected == 4:
                sub = choice("Motores", ["Configurar motor macOS → tvOS", "Configurar DepotDownloader"])
                if sub == 0:
                    configure_mac_engine(config)
                elif sub == 1:
                    configure_depot_downloader(config)
                if sub is not None:
                    pause()
            else:
                workflow(selected, config)
                pause()
        except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
            print(paint(f"\nError: {error}", RED))
            pause()


if __name__ == "__main__":
    raise SystemExit(main())
