#!/usr/bin/env python3
"""Runs on a throwaway test Mac. Starts a streaming host and lets the tests break the connection to it.

The tests ask for things over HTTP on this machine only, for example /net?kbps=5000&loss=0.02
"""
import base64
import http.server
import json
import os
import secrets
import ssl
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request

FOLDER = sys.argv[1]
SUNSHINE = sys.argv[2]
TIMECODE = sys.argv[3]
USER, PASSWORD = "test", secrets.token_urlsafe(16)  # New on every run, and gone with the machine.
PORTS = "47984:48010"
host = None


def sudo(*command, text=None):
    return subprocess.run(["sudo", *command], input=text, text=True, capture_output=True)


def network(kbps=0, loss=0.0, delay=0, queue_ms=400):
    """Limits both directions. All zeros removes every limit."""
    if not (kbps or loss or delay):
        sudo("pfctl", "-F", "all")
        return "clear"
    for pipe in ("1", "2"):
        options = ["pipe", pipe, "config", "delay", str(delay // 2), "plr", str(loss)]
        if kbps:
            size = max(16, min(1000, kbps * queue_ms // 8000))
            options += ["bw", f"{kbps}Kbit/s", "queue", f"{size}Kbytes"]
        done = sudo("dnctl", *options)
        if done.returncode:
            raise RuntimeError(done.stderr)
    rules = (f"dummynet out quick on lo0 proto {{ tcp, udp }} from any port {PORTS} to any pipe 1\n"
             f"dummynet out quick on lo0 proto {{ tcp, udp }} from any to any port {PORTS} pipe 2\n")
    done = sudo("pfctl", "-f", "-", text=rules)
    if done.returncode:
        raise RuntimeError(done.stderr)
    sudo("pfctl", "-e")
    return "limited"


def host_request(path, body=None):
    request = urllib.request.Request("https://127.0.0.1:47990" + path, method="GET" if body is None else "POST")
    request.add_header("Authorization", "Basic " + base64.b64encode(f"{USER}:{PASSWORD}".encode()).decode())
    data = None
    if body is not None:
        request.add_header("Content-Type", "application/json")
        data = json.dumps(body).encode()
    # The host makes its own certificate, and this never leaves the machine.
    context = ssl._create_unverified_context()
    return urllib.request.urlopen(request, data, timeout=10, context=context).read().decode()


def enter_pin(pin):
    sent = False
    end = time.monotonic() + 90
    while time.monotonic() < end:
        try:
            waiting = json.loads(host_request("/api/pin"))["pairings"]
            if waiting:
                sent = True
                return host_request("/api/pin", {"pairing_id": waiting[0]["id"], "pin": pin, "name": "Test phone"})
            if sent:
                return "accepted, though the answer came too late"
        except OSError as problem:  # The host is slow to answer while this Mac is busy.
            note(f"entering the PIN: {problem!r}")
        time.sleep(0.2)
    raise RuntimeError("Nobody is asking to pair")


def start_host():
    global host
    config = os.path.join(FOLDER, "sunshine.conf")
    log = open(os.path.join(FOLDER, "sunshine-output.txt"), "a")
    host = subprocess.Popen([SUNSHINE, config], stdout=log, stderr=log)
    for _ in range(480):
        try:
            urllib.request.urlopen("http://127.0.0.1:47989/serverinfo", timeout=1)
            return "started"
        except OSError:
            time.sleep(0.5)
    raise RuntimeError("The streaming host didn't start")


def stop_host():
    host.kill()
    host.wait()
    return "stopped"


def app_usage():
    """Memory in MB and CPU in percent of the app being tested."""
    lines = subprocess.run(["ps", "-axo", "rss=,%cpu=,command="], capture_output=True, text=True).stdout.splitlines()
    for line in lines:
        rss, cpu, command = line.split(None, 2)
        if "/Containers/Bundle/Application/" in command and "Runner" not in command and "PlugIns" not in command:
            return f"{int(rss) // 1024} {cpu}"
    return "0 0"


def write_settings(width, height, fps, mbps):
    """Gives the app fixed quality, as if someone had chosen it in its settings."""
    data = subprocess.run(["xcrun", "simctl", "get_app_container", "booted", "app.nearside.client", "data"],
                          capture_output=True, text=True, check=True).stdout.strip()
    folder = os.path.join(data, "Library", "Application Support")
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, "nearside.json"), "w") as file:
        json.dump({"hosts": [], "settings": {
            "maxMbps": 80, "maxMbpsOnMobile": 30, "picksQuality": False, "manualMbps": mbps,
            "manualMode": {"width": width, "height": height, "fps": fps}, "evensOutMotion": True, "hdr": False,
            "playSoundOnPC": False, "showsStats": False}}, file)
    return "written"


def note(text):
    print(time.strftime("%H:%M:%S", time.gmtime()) + f".{int(time.time() * 1000) % 1000:03} {text}", flush=True)


def notice_stalls():
    """Records when this Mac itself is too busy, so that isn't blamed on the app."""
    last_report = 0
    dead = None
    while True:
        if host and host is not dead and host.poll() not in (None, -9):  # The tests stop it with 9 on purpose.
            dead = host
            note(f"THE HOST DIED by itself, code {host.poll()}. Nothing after this says anything about the app.")
        start = time.monotonic()
        time.sleep(0.2)
        late = time.monotonic() - start - 0.2
        if late > 0.5 or start - last_report > 30:
            last_report = start
            busiest = subprocess.run(["ps", "-axro", "%cpu=,rss=,comm="], capture_output=True, text=True).stdout.splitlines()[:6]
            swap = subprocess.run(["sysctl", "-n", "vm.swapusage"], capture_output=True, text=True).stdout.split("free")[0].strip()
            names = ", ".join(f"{os.path.basename(line.split(None, 2)[2])} {line.split()[0]}% {int(line.split()[1]) // 1024} MB" for line in busiest)
            note(f"{f'STALL {late:.1f} s' if late > 0.5 else 'load'} {os.getloadavg()[0]:.1f}, swap {swap}; {names}")


def watch(seconds):
    # macOS may ask whether Sunshine can use the network, right on top of the phone.
    subprocess.run(["killall", "UserNotificationCenter"], capture_output=True)
    done = subprocess.run([TIMECODE, "watch", str(seconds)], capture_output=True, text=True, timeout=seconds + 60)
    return done.stdout.strip() or done.stderr.strip()[-500:]


def outage(seconds, watching):
    """Cuts the connection three seconds in, and restores it."""
    result = []
    watcher = threading.Thread(target=lambda: result.append(watch(watching)))
    watcher.start()
    time.sleep(3)
    network(loss=1)
    note("connection cut")
    time.sleep(seconds)
    network()
    note("connection back")
    watcher.join()
    return result[0] if result else "no result"


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        options = {key: values[0] for key, values in urllib.parse.parse_qs(url.query).items()}
        try:
            if url.path == "/net":
                reply = network(int(options.get("kbps", 0)), float(options.get("loss", 0)), int(options.get("delay", 0)))
            elif url.path == "/pin":
                reply = enter_pin(options["pin"])
            elif url.path == "/host":
                reply = start_host() if options["run"] == "1" else stop_host()
            elif url.path == "/watch":
                reply = watch(int(options["seconds"]))
            elif url.path == "/outage":
                reply = outage(float(options["seconds"]), int(options["watch"]))
            elif url.path == "/settings":
                reply = write_settings(*(int(options[name]) for name in ("width", "height", "fps", "mbps")))
            elif url.path == "/close":
                reply = host_request("/api/apps/close", {})
            elif url.path == "/load":
                reply = f"{os.getloadavg()[0]:.1f}"
            elif url.path == "/usage":
                reply = app_usage()
            elif url.path == "/picture":
                subprocess.run(["screencapture", "-x", os.path.join(FOLDER, os.path.basename(options["name"]) + ".png")])
                reply = "ok"
            else:
                reply = "unknown"
            if url.path in ("/net", "/host", "/outage", "/close"):
                note(f"{self.path} {reply}")
            self.send_response(200)
        except Exception as problem:  # Reported to the test, which fails with the message.
            self.send_response(500)
            reply = repr(problem)
        self.end_headers()
        self.wfile.write(reply.encode())

    def log_message(self, *_):
        pass


os.makedirs(FOLDER, exist_ok=True)
with open(os.path.join(FOLDER, "sunshine.conf"), "w") as file:
    file.write(f"file_state = {FOLDER}/state.json\ncredentials_file = {FOLDER}/state.json\nlog_path = {FOLDER}/sunshine.log\n"
               f"file_apps = {FOLDER}/apps.json\nmin_log_level = info\n")
with open(os.path.join(FOLDER, "apps.json"), "w") as file:
    json.dump({"env": {}, "apps": [{"name": "Desktop"}, {"name": "Second game"}]}, file)
subprocess.run([SUNSHINE, os.path.join(FOLDER, "sunshine.conf"), "--creds", USER, PASSWORD], capture_output=True, timeout=60)
print(start_host(), flush=True)
subprocess.Popen([TIMECODE, "show"])
threading.Thread(target=notice_stalls, daemon=True).start()
http.server.ThreadingHTTPServer(("127.0.0.1", 9900), Handler).serve_forever()
