#!/bin/bash
# Training kiosk setup — Ubuntu Server 24.04 LTS arm64 on Raspberry Pi 5.
#
# Run as the admin from the console (Ctrl+Alt+F2) or SSH; it restarts the kiosk screen itself.
#   First time, from the SD card:   sudo bash /boot/firmware/kiosk-setup.sh
#   After that, newest from GitHub: sudo kiosk-update
# Safe to re-run: every step rewrites its own files. To replace the training material, put the
# new folder at /boot/firmware/training and re-run; it is moved into /opt/training.
# This file is public (github.com/abhaydelgado/kiosk-training): no passwords, keys or training
# files in it.
# Settings (screensaver wait): /etc/training-kiosk.conf — edit on the Pi, kept across updates.
#
# Result: the Pi boots straight into a fullscreen list of everything under /opt/training.
# Presentations open in LibreOffice slideshow mode and videos in mpv; PDFs are shown by the list
# itself, a page at a time. Esc closes any of them and returns to the list.
#
# Boot chain:  getty@tty1 autologin (kiosk) -> ~/.bash_profile -> startx
#              -> /opt/training-kiosk/session.sh -> openbox + selector.py (respawned)
#
# Not here yet, on purpose: firewall, network off, USB storage block, read-only root,
# LibreOffice command lockdown.
#
# Admin access once the kiosk runs: Ctrl+Alt+F2 -> log in as kioskadmin.
# Logs: /var/log/kiosk-setup.log (this script) · journalctl -t training-kiosk (session)
#       ~kiosk/.local/share/xorg/Xorg.0.log (X server)

set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Run as root: sudo bash $0" >&2
    exit 1
fi
exec > >(tee -a /var/log/kiosk-setup.log) 2>&1
echo "=== kiosk-setup $(date -Is)"

export DEBIAN_FRONTEND=noninteractive

# write_file PATH MODE [OWNER] — content comes from stdin; parent directories are created.
write_file() {
    install -d "$(dirname "$1")"
    cat > "$1"
    chmod "$2" "$1"
    chown "${3:-root:root}" "$1"
}

# ---------------------------------------------------------------------------------------
echo "[1/6] Packages"
# X without a desktop (startx + openbox) · selector + viewers, LibreOffice on its GTK3 backend ·
# fonts (Carlito/Caladea are
# metric clones of Calibri/Cambria so decks keep their layout) · HDMI audio for embedded
# sounds and videos (LibreOffice plays media through GStreamer).
dpkg --configure -a   # finish anything a previous run left half-installed (power loss, Ctrl+C)
apt-get update
apt-get -y upgrade
apt-get -y install \
    xserver-xorg xinit xauth x11-xserver-utils openbox dbus-x11 dbus-user-session \
    python3-tk libreoffice-impress libreoffice-gtk3 poppler-utils mpv \
    fonts-dejavu-core fonts-liberation fonts-crosextra-carlito fonts-crosextra-caladea \
    pipewire pipewire-alsa pipewire-pulse wireplumber \
    gstreamer1.0-plugins-good gstreamer1.0-pulseaudio \
    curl ca-certificates
# Viewers earlier versions of this script installed and nothing uses now (no-op on a fresh install).
apt-get -y purge mupdf matchbox-window-manager

# ---------------------------------------------------------------------------------------
echo "[2/6] Kiosk account"
# The display account must never be an admin: an Imager-made "kiosk" user with sudo would
# end up as a passwordless autologin admin.
if id kiosk &>/dev/null && id -nG kiosk | grep -qw sudo; then
    echo "User 'kiosk' is in the sudo group. Use a separate admin account and remove it:" >&2
    echo "  sudo deluser kiosk sudo   then re-run this script." >&2
    exit 1
fi
id kiosk &>/dev/null || useradd --create-home --shell /bin/bash --comment "Training Kiosk" kiosk
usermod --append --groups video,input,render,audio,tty kiosk
passwd --lock kiosk   # no password at all: it only ever logs in through tty1 autologin

# ---------------------------------------------------------------------------------------
echo "[3/6] Training files"
# /boot/firmware/training is only a drop-box: the one place a Mac or PC can put files on the
# card. They are moved into /opt/training and removed from the boot partition, which is small
# (kernel updates need the space) and readable by every account.
if [[ -d /boot/firmware/training ]]; then
    rm -rf /opt/training
    cp -r /boot/firmware/training /opt/training
    chown -R root:root /opt/training
    find /opt/training -type d -exec chmod 0755 {} +
    find /opt/training -type f -exec chmod 0644 {} +
    rm -rf /boot/firmware/training
    echo "moved $(find /opt/training -type f | wc -l) files to /opt/training (root-owned, read-only to kiosk)"
else
    echo "no new files in /boot/firmware/training; keeping /opt/training ($(find /opt/training -type f 2>/dev/null | wc -l) files)"
fi

# ---------------------------------------------------------------------------------------
echo "[4/6] Display: Xorg driver, tty1 autologin, X session start"

# Pi 5: bind the vc4 KMS driver to Xorg's modesetting driver. Without it Xorg falls back
# to fbdev and exits with "Cannot run in framebuffer mode".
write_file /etc/X11/xorg.conf.d/99-vc4-kms.conf 0644 <<'EOF'
Section "OutputClass"
    Identifier "vc4"
    MatchDriver "vc4"
    Driver "modesetting"
    Option "PrimaryGPU" "true"
EndSection
EOF

write_file /etc/systemd/system/getty@tty1.service.d/autologin.conf 0644 <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin kiosk --noclear %I $TERM
EOF

write_file /home/kiosk/.bash_profile 0644 kiosk:kiosk <<'EOF'
# tty1 autologin starts the kiosk X session; a login anywhere else gets a normal shell.
# If X fails 3 times within 2 minutes, wait 5 minutes before trying again instead of
# flickering — and never leave a kiosk shell open on tty1.
if [ -z "$DISPLAY" ] && [ "$XDG_VTNR" = 1 ]; then
    fails=/tmp/training-kiosk-x-failures
    now=$(date +%s)
    recent=$(awk -v now="$now" '$1 > now - 120' "$fails" 2>/dev/null | wc -l)
    if [ "$recent" -lt 3 ]; then
        echo "$now" >> "$fails"
        exec startx /opt/training-kiosk/session.sh -- :0 vt1 -nolisten tcp
    fi
    echo "Training kiosk: X failed $recent times in 2 minutes. Retrying in 5 minutes."
    echo "Admin: Ctrl+Alt+F2, then check ~kiosk/.local/share/xorg/Xorg.0.log"
    exec sleep 300
fi
EOF

# ---------------------------------------------------------------------------------------
echo "[5/6] Kiosk app: session, window manager, selector, viewer settings"

write_file /opt/training-kiosk/session.sh 0755 <<'EOF'
#!/bin/bash
# Training kiosk X session — run by startx as the kiosk user.
exec > >(systemd-cat -t training-kiosk) 2>&1

# Highest resolution the monitor offers: the largest progressive mode, at the highest
# refresh rate listed for that size.
output=$(xrandr --query | awk '$2 == "connected" { print $1; exit }')
if [ -n "$output" ]; then
    read -r mode rate < <(xrandr --query | awk -v out="$output" '
        $1 == out { inside = 1; next }
        /^[^ ]/   { inside = 0 }
        inside && $1 ~ /^[0-9]+x[0-9]+$/ {
            split($1, wh, "x"); pixels = wh[1] * wh[2]
            for (i = 2; i <= NF; i++) {
                r = $i; gsub(/[*+]/, "", r)
                if (r == "") continue
                if (pixels > best || (pixels == best && r + 0 > top)) {
                    best = pixels; top = r + 0; mode = $1; hz = r
                }
            }
        }
        END { if (mode != "") print mode, hz }')
    if [ -n "$mode" ]; then
        echo "display: $output -> $mode @ $rate Hz"
        xrandr --output "$output" --mode "$mode" --rate "$rate"
    fi
fi

xset s off
xset s noblank
xset -dpms
xsetroot -solid black

# LibreOffice only starts playing a --show presentation once its window is active. Its built-in
# X11 backend (the default when no desktop is installed) doesn't take focus reliably; the GTK3
# backend that Ubuntu desktops use does.
export SAL_USE_VCLPLUGIN=gtk3

# openbox keeps the training list above LibreOffice's editor window, so the editor is never
# seen while a deck loads; the fullscreen slideshow is the only thing that can cover the list.
openbox --config-file /opt/training-kiosk/openbox.xml &

while true; do
    python3 /opt/training-kiosk/selector.py
    echo "selector exited with status $?, restarting"
    sleep 2
done
EOF

# Stacking, bottom to top: ordinary windows (LibreOffice's editor) < the training list (layer
# "above") < whichever fullscreen window has focus (the slideshow, a video). Openbox only
# keeps a fullscreen window on that top layer while it is focused, so the viewers are told to
# take focus. No menus and no key bindings; clicking only focuses.
write_file /opt/training-kiosk/openbox.xml 0644 <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<openbox_config xmlns="http://openbox.org/3.4/rc">
  <focus>
    <focusNew>yes</focusNew>
    <followMouse>no</followMouse>
  </focus>
  <desktops>
    <number>1</number>
  </desktops>
  <keyboard/>
  <mouse>
    <context name="Client">
      <mousebind button="Left" action="Press">
        <action name="Focus"/>
      </mousebind>
    </context>
  </mouse>
  <applications>
    <application class="Trainingkiosk">
      <layer>above</layer>
    </application>
    <application class="*ffice*">
      <focus>yes</focus>
    </application>
    <application class="mpv">
      <focus>yes</focus>
    </application>
  </applications>
</openbox_config>
EOF

# mpv's default Esc only leaves fullscreen; make it close the video like the other viewers.
write_file /opt/training-kiosk/mpv-input.conf 0644 <<'EOF'
ESC quit
EOF

write_file /opt/training-kiosk/selector.py 0755 <<'EOF'
#!/usr/bin/env python3
"""Training kiosk selector: lists /opt/training and opens the chosen file fullscreen.

Presentations play in LibreOffice's slideshow and videos in mpv. PDFs are shown right here, a page
at a time, so nothing with menus or save dialogs ever opens for them. While a file is opening the
screen dims under a spinning wheel and ignores the mouse and keyboard.

Keys: arrows move · Enter opens a file or folds a folder · Esc closes a PDF, cancels a file that
never finished opening, or folds every folder and returns to the top of the list.

After SCREENSAVER_SECONDS (from /etc/training-kiosk.conf) without keyboard or mouse use on the list,
the wallpaper covers the screen until a key, click or mouse movement.
"""

import math
import os
import re
import signal
import subprocess
import tempfile
import time
import tkinter as tk
from pathlib import Path
from tkinter import ttk

TRAINING = Path("/opt/training")
SOFFICE = ["soffice", "--norestore", "--nologo", "--nodefault", "--show"]
MPV = ["mpv", "--fs", "--no-terminal", "--input-conf=/opt/training-kiosk/mpv-input.conf"]
PDF = None  # shown by the selector itself
VIEWERS = {
    ".pps": SOFFICE, ".ppsx": SOFFICE, ".ppt": SOFFICE, ".pptx": SOFFICE,
    ".pdf": PDF,
    ".mpg": MPV, ".mpeg": MPV, ".mp4": MPV,
}
PAGE_FORMAT = "png"  # pdftoppm output; Tk 8.6 reads PNG
OPEN_TIMEOUT = 120   # seconds a file may take to appear before opening is given up
CONFIG = Path("/etc/training-kiosk.conf")
WALLPAPER = Path("/opt/training-kiosk/wallpaper.png")
SCREENSAVER_DEFAULT = 300  # seconds, when the config file is missing or the value unreadable
WAKE_DISTANCE = 10         # pixels the mouse must move to wake the screen (ignores jitter)

NORMAL = {"bg": "#111827", "panel": "#1f2937", "fg": "#f9fafb", "dim": "#9ca3af", "accent": "#2563eb"}
SHADE = 0.4  # brightness kept while loading: looks like a dark see-through layer over the list


def shade(colour, factor):
    r, g, b = (int(colour[i:i + 2], 16) for i in (1, 3, 5))
    return "#%02x%02x%02x" % (int(r * factor), int(g * factor), int(b * factor))


def mix(a, b, t):
    """Colour t of the way from a to b."""
    ca = [int(a[i:i + 2], 16) for i in (1, 3, 5)]
    cb = [int(b[i:i + 2], 16) for i in (1, 3, 5)]
    return "#%02x%02x%02x" % tuple(round(x + (y - x) * t) for x, y in zip(ca, cb))


LOADING = {name: shade(colour, SHADE) for name, colour in NORMAL.items()}


def label(name):
    return name.replace("_", " ")


def fit(size, box):
    """The largest size with size's proportions that fits inside box."""
    scale = min(box[0] / size[0], box[1] / size[1])
    return max(1, round(size[0] * scale)), max(1, round(size[1] * scale))


def picture_pdf(ppm, pdf):
    """Wrap a binary PPM in a one-page PDF of the same size, so pdftoppm can scale it."""
    data = Path(ppm).read_bytes()
    header = re.match(rb"P6\s+(\d+)\s+(\d+)\s+255\s", data)
    width, height = int(header[1]), int(header[2])
    pixels = data[header.end():]
    content = b"q %d 0 0 %d 0 0 cm /Im Do Q" % (width, height)
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %d %d] /Resources << /XObject << /Im 5 0 R"
        b" >> >> /Contents 4 0 R >>" % (width, height),
        b"<< /Length %d >>\nstream\n%s\nendstream" % (len(content), content),
        b"<< /Type /XObject /Subtype /Image /Width %d /Height %d /ColorSpace /DeviceRGB"
        b" /BitsPerComponent 8 /Interpolate true /Length %d >>\nstream\n" % (width, height,
                                                                             len(pixels))
        + pixels + b"\nendstream",
    ]
    out = bytearray(b"%PDF-1.4\n")
    offsets = []
    for number, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % number + body + b"\nendobj\n"
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)
    out += b"".join(b"%010d 00000 n \n" % offset for offset in offsets)
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objects) + 1,
                                                                             xref)
    Path(pdf).write_bytes(out)


class Selector:
    SPOKES = 12

    def __init__(self, root):
        self.root = root
        self.paths = {}     # tree item id -> file
        self.viewer = None  # running LibreOffice / mpv process, if any
        self.covered = False  # the viewer's window has covered this one
        self.opened_at = 0.0
        self.pdf = None     # state of the PDF being shown, if any
        self.loading = False

        root.title("Employee Training")
        root.attributes("-fullscreen", True)
        root.protocol("WM_DELETE_WINDOW", lambda: None)
        self.screen = (root.winfo_screenwidth(), root.winfo_screenheight())

        # Text size in pixels from the screen height, so 1080p and 4K look the same.
        px = self.px = max(16, self.screen[1] // 40)
        self.font = ("DejaVu Sans", -px)
        self.style = ttk.Style(root)
        self.style.theme_use("clam")
        self.style.configure("Treeview", font=self.font, rowheight=int(px * 1.9), indent=px,
                             borderwidth=0)
        self.style.configure("Vertical.TScrollbar", arrowsize=px)

        self.title = tk.Label(root, text="Employee Training", font=("DejaVu Sans", -2 * px, "bold"))
        self.title.pack(pady=(2 * px, px // 2))
        self.hint = tk.Label(root, font=self.font,
                             text="Choose a training and press Open. Press Esc to close it and return here.")
        self.hint.pack(pady=(0, px))

        self.frame = tk.Frame(root)
        self.frame.pack(fill="both", expand=True, padx=3 * px)
        self.tree = ttk.Treeview(self.frame, show="tree", selectmode="browse")
        self.tree.tag_configure("folder", font=("DejaVu Sans", -px, "bold"))
        scroll = ttk.Scrollbar(self.frame, orient="vertical", command=self.tree.yview)
        self.tree.configure(yscrollcommand=scroll.set)
        scroll.pack(side="right", fill="y")
        self.tree.pack(side="left", fill="both", expand=True)
        self.tree.bind("<Double-Button-1>", self.activate)
        self.tree.bind("<Return>", self.activate)

        self.open_button = tk.Button(root, text="Open", command=self.activate, relief="flat",
                                     font=("DejaVu Sans", -px, "bold"), padx=3 * px, pady=px // 2)
        self.open_button.pack(pady=px)
        self.status = tk.Label(root, font=self.font)
        self.status.pack(pady=(0, px))

        # PDF page view: covers the whole window while a PDF is open.
        self.page_view = tk.Label(root, bg="black")
        self.page_info = tk.Label(root, bg="black", fg=NORMAL["dim"], font=self.font)
        for key in ("<Right>", "<Down>", "<Next>", "<space>", "<Button-1>"):
            self.page_view.bind(key, lambda e: self.turn(1))
        for key in ("<Left>", "<Up>", "<Prior>", "<BackSpace>"):
            self.page_view.bind(key, lambda e: self.turn(-1))

        # Loading overlay: a spinning wheel with "Opening <name> ..." under it, in the centre of
        # the dimmed screen. Created last so it sits above everything else, the PDF view included.
        r = int(2.2 * px)
        width = int(self.screen[0] * 0.6)
        height = 2 * r + 5 * px                      # wheel + up to two lines of caption
        self.overlay = tk.Canvas(root, width=width, height=height, highlightthickness=0,
                                 bg=LOADING["panel"])
        cx, cy = width / 2, r + px / 2
        self.spokes = []
        for i in range(self.SPOKES):  # spoke 0 points at 12 o'clock, then clockwise
            angle = 2 * math.pi * i / self.SPOKES
            dx, dy = math.sin(angle), -math.cos(angle)
            self.spokes.append(self.overlay.create_line(
                cx + dx * r * 0.5, cy + dy * r * 0.5, cx + dx * r, cy + dy * r,
                width=max(3, r // 5), capstyle="round"))
        self.caption = self.overlay.create_text(cx, 2 * r + 2 * px, anchor="n", justify="center",
                                                width=width - 2 * px, fill=NORMAL["fg"],
                                                font=self.font)
        self.spin_step = 0
        self.overlay.bind("<Key>", self.overlay_key)
        self.page_view.bind("<Tab>", lambda e: "break")  # keep the keyboard on the page

        # Screensaver: the wallpaper over the whole window. Created last so it covers everything.
        self.saver = tk.Label(root, bg="black")
        self.saver.bind("<Key>", self.wake)
        self.saver.bind("<Button>", self.wake)
        self.saver.bind("<Motion>", self.saver_motion)
        self.wallpaper = None
        self.wallpaper_job = None  # the wallpaper being scaled to the screen, while that runs
        self.saver_seconds = SCREENSAVER_DEFAULT
        self.config_stamp = "unread"
        self.last_input = self.list_since = time.monotonic()
        self.saver_pointer = (0, 0)
        for event in ("<Key>", "<Button>", "<Motion>"):
            root.bind_all(event, self.note_input, add="+")

        root.bind("<Escape>", self.escape)
        root.bind("<Visibility>", self.visibility)
        self.apply_palette(NORMAL)

        count = self.populate("", TRAINING)
        self.status.config(text=f"{count} trainings available" if count
                           else f"No training files found in {TRAINING}")
        self.reset_view()
        root.focus_force()
        root.after(1000, self.load_wallpaper)
        self.watch_idle()

    # ----- list -------------------------------------------------------------------------------

    def populate(self, parent, directory):
        """Add supported files under directory to the tree; returns how many were added."""
        try:
            entries = sorted(directory.iterdir(), key=lambda p: (p.is_file(), p.name.lower()))
        except OSError:
            return 0
        count = 0
        for path in entries:
            if path.name.startswith(".") or path.is_symlink():
                continue
            if path.is_dir():
                node = self.tree.insert(parent, "end", text=label(path.name), tags=("folder",))
                added = self.populate(node, path)
                if added:
                    count += added
                else:
                    self.tree.delete(node)  # hide folders with nothing viewable
            elif path.suffix.lower() in VIEWERS:
                self.paths[self.tree.insert(parent, "end", text=label(path.stem))] = path
                count += 1
        return count

    def items(self, parent=""):
        for item in self.tree.get_children(parent):
            yield item
            yield from self.items(item)

    def reset_view(self):
        """Fold every folder and put the highlight on the first entry, so the arrow keys work
        straight away without the mouse."""
        for item in self.items():
            self.tree.item(item, open=False)
        first = next(iter(self.tree.get_children("")), None)
        if first:
            self.tree.selection_set(first)
            self.tree.focus(first)
            self.tree.see(first)
        self.tree.focus_set()

    def activate(self, event=None):
        # Returning "break" stops Treeview's own double-click toggle from running as well.
        item = self.tree.focus()
        if not item or self.loading or self.pdf is not None:
            return "break"
        if item not in self.paths:  # a folder: open or close it
            self.tree.item(item, open=not self.tree.item(item, "open"))
            return "break"
        path = self.paths[item]
        command = VIEWERS[path.suffix.lower()]
        if command is PDF:
            self.open_pdf(path)
            return "break"
        self.finish_viewer()  # a viewer left over from before, if any
        try:
            # Own process group, so the whole of LibreOffice can be ended in one go.
            self.viewer = subprocess.Popen(command + [str(path)], start_new_session=True)
        except OSError as error:
            self.status.config(text=f"Could not open {path.name}: {error}")
            return "break"
        self.status.config(text="")
        self.covered = False
        self.opened_at = time.monotonic()
        self.show_overlay(path)
        viewer = self.viewer
        self.root.after(500, lambda: self.watch_viewer(viewer, path))
        return "break"

    # A viewer is finished when its window has gone from the screen, not when its program ends:
    # after a slideshow LibreOffice keeps running behind this window, which is why it gets
    # closed here rather than waited for.

    def visibility(self, event):
        if event.widget is not self.root or self.viewer is None:
            return
        if event.state == "VisibilityFullyObscured":
            self.covered = True  # the slideshow or video is up: opening is over
            if self.loading:
                self.hide_overlay()
        elif self.covered:
            self.finish_viewer()  # its window has closed (Esc): back to the list

    def watch_viewer(self, viewer, path):
        if viewer is not self.viewer:
            return  # already finished
        if viewer.poll() is not None:
            self.finish_viewer()
        elif self.loading and time.monotonic() - self.opened_at > OPEN_TIMEOUT:
            self.finish_viewer()
            self.status.config(text=f"Could not open {path.name}")
        else:
            self.root.after(500, lambda: self.watch_viewer(viewer, path))

    def finish_viewer(self):
        viewer, self.viewer = self.viewer, None
        self.covered = False
        if viewer is None:
            return
        self.stop(viewer)
        if self.loading:
            self.hide_overlay()
        self.root.lift()
        self.root.focus_force()
        self.tree.focus_set()

    def stop(self, viewer, ask=True):
        """End the viewer's whole process group: ask it to quit, then kill whatever is left 3 s
        later."""
        try:
            os.killpg(viewer.pid, signal.SIGTERM if ask else signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        if ask:
            self.root.after(3000, lambda: self.stop(viewer, ask=False))
            self.reap(viewer)

    def reap(self, viewer):
        if viewer.poll() is None:
            self.root.after(200, lambda: self.reap(viewer))

    def escape(self, event=None):
        if self.viewer is not None:
            self.finish_viewer()  # a file that never came to the front
        elif self.pdf is not None:
            self.close_pdf()
        else:
            self.reset_view()

    # ----- loading overlay --------------------------------------------------------------------

    def apply_palette(self, p):
        self.root.configure(bg=p["bg"])
        self.title.configure(bg=p["bg"], fg=p["fg"])
        for widget in (self.hint, self.status):
            widget.configure(bg=p["bg"], fg=p["dim"])
        self.frame.configure(bg=p["bg"])
        self.open_button.configure(bg=p["accent"], fg=p["fg"], activebackground=p["accent"],
                                   activeforeground=p["fg"])
        self.style.configure("Treeview", background=p["panel"], fieldbackground=p["panel"],
                             foreground=p["fg"])
        self.style.map("Treeview", background=[("selected", p["accent"])],
                       foreground=[("selected", p["fg"])])
        self.style.configure("Vertical.TScrollbar", background=p["panel"], troughcolor=p["bg"])

    def show_overlay(self, path):
        self.loading = True
        self.apply_palette(LOADING)
        self.overlay.itemconfigure(self.caption, text=f"Opening {label(path.stem)} ...")
        self.overlay.place(relx=0.5, rely=0.5, anchor="center")
        self.spin()
        # Every click and key now goes to the overlay, which ignores them (Esc still cancels).
        self.overlay.grab_set()
        self.overlay.focus_set()

    def overlay_key(self, event):
        # While the wheel spins, Esc (cancel) is the only key that does anything; "break" also
        # stops Tab from moving the keyboard back to the list.
        if event.keysym == "Escape":
            self.escape()
        return "break"

    def spin(self):
        if not self.loading:
            return
        for i, spoke in enumerate(self.spokes):
            age = (self.spin_step - i) % self.SPOKES   # 0 = brightest, head moves clockwise
            self.overlay.itemconfigure(spoke, fill=mix(NORMAL["fg"], LOADING["panel"],
                                                       0.15 + 0.85 * age / self.SPOKES))
        self.spin_step = (self.spin_step + 1) % self.SPOKES
        self.root.after(80, self.spin)

    def hide_overlay(self):
        self.loading = False
        self.overlay.grab_release()
        self.overlay.place_forget()
        self.apply_palette(NORMAL)
        if self.pdf is None:
            self.tree.focus_set()

    # ----- screensaver ------------------------------------------------------------------------

    def read_config(self):
        """SCREENSAVER_SECONDS from CONFIG (KEY=value lines, # comments), re-read whenever the
        file changes, so an edit applies within a second."""
        try:
            stamp = CONFIG.stat().st_mtime_ns
        except OSError:
            stamp = None
        if stamp == self.config_stamp:
            return
        self.config_stamp = stamp
        try:
            text = CONFIG.read_text()
        except OSError:
            text = ""
        settings = {}
        for line in text.splitlines():
            key, sep, value = line.split("#", 1)[0].partition("=")
            if sep:
                settings[key.strip()] = value.strip().strip("\"'")
        try:
            self.saver_seconds = max(0, int(settings.get("SCREENSAVER_SECONDS",
                                                         SCREENSAVER_DEFAULT)))
        except ValueError:
            self.saver_seconds = SCREENSAVER_DEFAULT

    def note_input(self, event):
        self.last_input = time.monotonic()

    def watch_idle(self):
        """Once a second: bring the wallpaper up after saver_seconds of quiet on the list. Never
        while a file is opening or open, and the wait starts again when one closes."""
        self.read_config()
        now = time.monotonic()
        on_list = (self.viewer is None and self.pdf is None and not self.loading
                   and not self.saver.winfo_manager())
        if not on_list:
            self.list_since = now
        elif self.saver_seconds and now - max(self.last_input, self.list_since) >= self.saver_seconds:
            self.show_saver()
        self.root.after(1000, self.watch_idle)

    def load_wallpaper(self):
        """Make the wallpaper as large as fits on the screen, proportions kept; the label centres
        it on black. Tk can only shrink by whole factors, so pdftoppm does the scaling, smoothly,
        in the background: the picture goes in as a one-page PDF."""
        if self.wallpaper is not None or self.wallpaper_job is not None:
            return
        try:
            image = tk.PhotoImage(file=str(WALLPAPER))
        except tk.TclError:
            return  # none installed: the screen just goes black
        size = fit((image.width(), image.height()), self.screen)
        if size == (image.width(), image.height()):
            self.wallpaper = image
            return
        folder = tempfile.TemporaryDirectory(prefix="training-wallpaper-",
                                             dir=os.environ.get("XDG_RUNTIME_DIR"))
        ppm, pdf, out = (os.path.join(folder.name, name) for name in ("full.ppm", "full.pdf", "fit"))
        try:
            image.write(ppm, format="ppm")
            picture_pdf(ppm, pdf)
            os.remove(ppm)
            command = ["pdftoppm", "-singlefile", "-scale-to-x", str(size[0]),
                       "-scale-to-y", str(size[1]), pdf, out]
            if PAGE_FORMAT == "png":
                command.insert(1, "-png")
            job = subprocess.Popen(command, stderr=subprocess.DEVNULL)
        except (OSError, tk.TclError, TypeError):
            job = None
        self.wallpaper_job = (job, folder, f"{out}.{PAGE_FORMAT}", image, size)
        self.poll_wallpaper()

    def poll_wallpaper(self):
        job, folder, out, original, size = self.wallpaper_job
        if job is not None and job.poll() is None:
            self.root.after(200, self.poll_wallpaper)
            return
        try:
            self.wallpaper = tk.PhotoImage(file=out) if job and job.returncode == 0 else None
        except tk.TclError:
            self.wallpaper = None
        if self.wallpaper is None:
            # pdftoppm failed: shrink by the smallest whole factor that fits instead (coarser).
            factor = max(-(-original.width() // self.screen[0]),
                         -(-original.height() // self.screen[1]))
            self.wallpaper = original.subsample(factor)
        folder.cleanup()
        self.wallpaper_job = None
        if self.saver.winfo_manager():
            self.saver.config(image=self.wallpaper)

    def show_saver(self):
        self.reset_view()  # the next person starts at the top of the list
        self.load_wallpaper()
        self.saver.config(image=self.wallpaper or "")
        self.saver.place(x=0, y=0, relwidth=1, relheight=1)
        self.saver.lift()
        self.saver_pointer = self.root.winfo_pointerxy()
        # Every key and click now goes to the wallpaper, which only wakes the screen.
        self.saver.grab_set()
        self.saver.focus_set()

    def saver_motion(self, event):
        x, y = self.saver_pointer
        if abs(event.x_root - x) + abs(event.y_root - y) >= WAKE_DISTANCE:
            return self.wake(event)
        return "break"

    def wake(self, event=None):
        self.saver.grab_release()
        self.saver.place_forget()
        self.last_input = time.monotonic()
        self.tree.focus_set()
        return "break"  # the waking key or click does nothing else

    # ----- PDF view ---------------------------------------------------------------------------

    def open_pdf(self, path):
        try:
            info = subprocess.run(["pdfinfo", str(path)], capture_output=True, text=True).stdout
            pages = int(re.search(r"^Pages:\s+(\d+)", info, re.M).group(1))
            info = subprocess.run(["pdfinfo", "-f", "1", "-l", str(pages), str(path)],
                                  capture_output=True, text=True).stdout
            sizes = [(float(w), float(h)) for w, h in
                     re.findall(r"^Page\s+\d+ size:\s+([\d.]+) x ([\d.]+)", info, re.M)]
        except (OSError, AttributeError, ValueError):
            sizes = []
        if not sizes:
            self.status.config(text=f"Could not open {path.name}")
            return
        self.pdf = {"path": path, "sizes": sizes, "page": 0, "images": {}, "next": 0, "proc": None,
                    "dir": tempfile.TemporaryDirectory(prefix="training-pdf-",
                                                       dir=os.environ.get("XDG_RUNTIME_DIR"))}
        self.show_overlay(path)
        self.render_next()

    def render_next(self):
        """Render the pages in order in the background, one pdftoppm at a time, each scaled to
        fit the screen."""
        pdf = self.pdf
        if pdf is None or pdf["next"] >= len(pdf["sizes"]):
            return
        index = pdf["next"]
        pw, ph = pdf["sizes"][index]
        scale = min(self.screen[0] / pw, self.screen[1] / ph)
        out = os.path.join(pdf["dir"].name, f"page{index}")
        command = ["pdftoppm", "-singlefile", "-f", str(index + 1), "-l", str(index + 1),
                   "-scale-to-x", str(round(pw * scale)), "-scale-to-y", str(round(ph * scale)),
                   str(pdf["path"]), out]
        if PAGE_FORMAT == "png":
            command.insert(1, "-png")
        pdf["proc"] = subprocess.Popen(command, stderr=subprocess.DEVNULL)
        self.root.after(100, self.poll_render)

    def poll_render(self):
        pdf = self.pdf
        if pdf is None:
            return
        if pdf["proc"].poll() is None:
            self.root.after(100, self.poll_render)
            return
        index = pdf["next"]
        file = os.path.join(pdf["dir"].name, f"page{index}.{PAGE_FORMAT}")
        try:
            pdf["images"][index] = tk.PhotoImage(file=file) if pdf["proc"].returncode == 0 else None
        except tk.TclError:
            pdf["images"][index] = None
        pdf["next"] += 1
        pdf["proc"] = None
        if index == pdf["page"]:
            self.show_page()
        self.render_next()

    def show_page(self):
        pdf = self.pdf
        index, total = pdf["page"], len(pdf["sizes"])
        if self.loading:
            self.hide_overlay()
            self.page_view.place(x=0, y=0, relwidth=1, relheight=1)
            self.page_info.place(relx=0.5, rely=1.0, anchor="s")
            self.page_view.focus_set()
        if index not in pdf["images"]:
            self.page_info.config(text=f"Loading page {index + 1} of {total} ...")
            return
        image = pdf["images"][index]
        if image is None:
            self.page_view.config(image="", text="This page could not be shown.", fg=NORMAL["fg"],
                                  font=self.font)
        else:
            self.page_view.config(image=image, text="")
        self.page_info.config(text=f"Page {index + 1} of {total}   ·   arrow keys to turn pages"
                                   f"   ·   Esc to close")

    def turn(self, step):
        pdf = self.pdf
        if pdf is None:
            return
        index = min(max(pdf["page"] + step, 0), len(pdf["sizes"]) - 1)
        if index != pdf["page"]:
            pdf["page"] = index
            self.show_page()

    def close_pdf(self):
        pdf, self.pdf = self.pdf, None
        if pdf["proc"] is not None and pdf["proc"].poll() is None:
            pdf["proc"].kill()
            pdf["proc"].wait()
        pdf["dir"].cleanup()
        if self.loading:
            self.hide_overlay()
        self.page_view.config(image="")
        self.page_view.place_forget()
        self.page_info.place_forget()
        self.root.focus_force()
        self.tree.focus_set()


if __name__ == "__main__":
    # The window class is what openbox matches to keep this window above LibreOffice's editor.
    # Tk title-cases it, so the X class is "Trainingkiosk" — the spelling openbox.xml uses.
    root = tk.Tk(className="trainingkiosk")
    Selector(root)
    root.mainloop()
EOF

# LibreOffice: very high macro security — macros only run from trusted locations, and none are set.
write_file /home/kiosk/.config/libreoffice/4/user/registrymodifications.xcu 0644 kiosk:kiosk <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<oor:items xmlns:oor="http://openoffice.org/2001/registry" xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
  <item oor:path="/org.openoffice.Office.Common/Security/Scripting"><prop oor:name="MacroSecurityLevel" oor:op="fuse"><value>3</value></prop></item>
</oor:items>
EOF

# Settings the admin edits on the Pi. Written only when missing, so edits survive kiosk-update.
if [[ ! -f /etc/training-kiosk.conf ]]; then
    write_file /etc/training-kiosk.conf 0644 <<'EOF'
# Training kiosk settings. Edit with:  sudo nano /etc/training-kiosk.conf
# A saved change applies within a second, no restart. kiosk-update never overwrites this file.

# Seconds without keyboard or mouse use on the training list before the wallpaper covers the
# screen (300 = 5 minutes). Never comes on while a presentation, PDF or video is open.
# 0 turns it off.
SCREENSAVER_SECONDS=10
EOF
fi

# Screensaver wallpaper: one dropped on the card as /boot/firmware/wallpaper.png wins (and is
# removed from there); otherwise the repo's nammo.png; with neither (offline) the installed one
# stays. KIOSK_COMMIT comes from kiosk-update, so the picture matches this script's version.
if [[ -f /boot/firmware/wallpaper.png ]]; then
    install -m 0644 /boot/firmware/wallpaper.png /opt/training-kiosk/wallpaper.png
    rm -f /boot/firmware/wallpaper.png
    echo "wallpaper: from the SD card"
elif curl -fsSL --max-time 60 -o /opt/training-kiosk/wallpaper.png.new \
        "https://raw.githubusercontent.com/abhaydelgado/kiosk-training/${KIOSK_COMMIT:-main}/nammo.png"; then
    install -m 0644 /opt/training-kiosk/wallpaper.png.new /opt/training-kiosk/wallpaper.png
    rm -f /opt/training-kiosk/wallpaper.png.new
    echo "wallpaper: from GitHub"
else
    rm -f /opt/training-kiosk/wallpaper.png.new
    echo "wallpaper: not downloaded; $([[ -f /opt/training-kiosk/wallpaper.png ]] && echo keeping the installed one || echo the screensaver shows black)"
fi

# kiosk-update: fetches the newest version of this script from GitHub and runs it, so changes
# reach the Pi without taking the SD card out.
write_file /usr/local/sbin/kiosk-update 0755 <<'EOF'
#!/bin/bash
# Download the newest kiosk-setup.sh from GitHub and run it.   Usage: sudo kiosk-update
set -euo pipefail
REPO=abhaydelgado/kiosk-training
BRANCH=main

if [[ $EUID -ne 0 ]]; then
    echo "Run as root: sudo kiosk-update" >&2
    exit 1
fi
# The branch's newest commit first: raw.githubusercontent.com can serve a branch's files up to
# 5 minutes stale, a commit's files never change. The ?t= stops a cached answer for the commit.
commit=$(curl -fsSL --max-time 20 -H "Accept: application/vnd.github.sha" \
    "https://api.github.com/repos/$REPO/commits/$BRANCH?t=$(date +%s)")
if [[ ! $commit =~ ^[0-9a-f]{40}$ ]]; then
    echo "GitHub did not answer with a commit; nothing changed. Is the network up?" >&2
    exit 1
fi
script=$(mktemp /root/kiosk-setup.XXXXXX)
trap 'rm -f "$script"' EXIT
curl -fsSL --max-time 120 -o "$script" "https://raw.githubusercontent.com/$REPO/$commit/kiosk-setup.sh"
if [[ "$(head -n 1 "$script")" != "#!/bin/bash" ]] || ! bash -n "$script"; then
    echo "Downloaded kiosk-setup.sh is not a complete script; nothing changed." >&2
    exit 1
fi
echo "Running kiosk-setup.sh from $REPO at ${commit:0:7}"
KIOSK_COMMIT=$commit bash "$script"
EOF

# ---------------------------------------------------------------------------------------
echo "[6/6] Finish"
chown -R kiosk:kiosk /home/kiosk   # write_file made the .config parents as root
systemctl daemon-reload
# Restart the kiosk screen on tty1 so the changes take effect without a reboot — unless this
# script is itself running on tty1, where the restart would kill it.
if [[ "$(tty)" == /dev/tty1 ]]; then
    echo "Done. Reboot to start the kiosk:  sudo reboot"
else
    systemctl restart getty@tty1.service
    echo "Done. Kiosk restarted on tty1 (Ctrl+Alt+F1)."
fi
