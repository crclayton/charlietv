#!/usr/bin/env python3
"""Voice channel changer for CharlieTV.

Listens on the USB mic and writes "next" / "prev" to CharlieTV's command FIFO
when it hears the word "next" or "back" on its own. Recognition is offline
(Vosk) and limited to those two words, so it's light on CPU.

While the mic is live it keeps /tmp/charlietv3-voice in place, which tells
channel_osd3.lua to show the voice controls on the info screen.

Audio comes in through the drive's bundled ffmpeg (bin/), so nothing has to be
installed on the machine.

The mic is found automatically: a USB sound card that can record, preferring
one whose name says it's a mic (so a webcam or monitor mic is the fallback).
It prints what it's listening on, or why it can't, to CharlieTV's terminal.

Env overrides:
  CHARLIETV_MIC        ALSA device to use instead (e.g. plughw:CARD=Mic)
  CHARLIETV_VOICE_CONF minimum word confidence 0-1 (default 0.85)
"""
import glob, json, os, re, shutil, signal, stat, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
MODEL = os.path.join(HERE, "vosk-model-small-en-us-0.15")
FIFO = "/tmp/charlietv3-cmd"
LIVE_FLAG = "/tmp/charlietv3-voice"
ERR_LOG = "/tmp/charlietv3-voice-ffmpeg.log"   # last capture attempt's errors
BIN = os.path.join(os.path.dirname(HERE), "bin")
FFMPEG = os.path.join(BIN, "ffmpeg")
# The static ffmpeg can't load the plugins the system ALSA config pulls in
# (PulseAudio/PipeWire), so it gets a minimal config of its own. Copied to
# /tmp because ALSA_CONFIG_PATH splits on spaces ("TOSHIBA EXT").
ALSA_CONF = "/tmp/charlietv3-alsa.conf"
shutil.copyfile(os.path.join(BIN, "alsa.conf"), ALSA_CONF)
FFMPEG_ENV = dict(os.environ, ALSA_CONFIG_PATH=ALSA_CONF)
MIN_CONF = float(os.environ.get("CHARLIETV_VOICE_CONF", "0.85"))
COOLDOWN = 1.0          # seconds between accepted commands
RATE = 16000
WORDS = {"next": "next", "back": "prev"}

from vosk import Model, KaldiRecognizer, SetLogLevel
SetLogLevel(-1)


def send(cmd):
    try:
        if not stat.S_ISFIFO(os.stat(FIFO).st_mode):
            return
        # CharlieTV keeps the FIFO open read/write, so this never blocks;
        # O_NONBLOCK just makes sure we fail instead of hang if it isn't.
        fd = os.open(FIFO, os.O_WRONLY | os.O_NONBLOCK)
        try:
            os.write(fd, (cmd + "\n").encode())
        finally:
            os.close(fd)
    except OSError:
        pass


MIC_WORDS = re.compile(r"mic|meteor|samson|yeti|snowball|rode|fifine|maono|audio-technica|shure|hyperx|elgato", re.I)
CAM_WORDS = re.compile(r"cam|webcam|display|monitor|hdmi|dock", re.I)


def find_mic():
    """(ALSA device, description) of the best USB mic, or (None, None)."""
    if os.environ.get("CHARLIETV_MIC"):
        return os.environ["CHARLIETV_MIC"], os.environ["CHARLIETV_MIC"]
    best = None
    try:
        cards = open("/proc/asound/cards").read()
    except OSError:
        return None, None
    # " 2 [Mic            ]: USB-Audio - Samson Meteor Mic"
    for num, cid, driver, name in re.findall(
            r"^\s*(\d+) \[(\S+)\s*\]: (\S+) - (.*)$", cards, re.M):
        if driver != "USB-Audio":
            continue
        caps = sorted(glob.glob(f"/proc/asound/card{num}/pcm*c"))
        if not caps:
            continue
        dev = re.search(r"pcm(\d+)c$", caps[0]).group(1)
        rank = 0 if MIC_WORDS.search(name) else 2 if CAM_WORDS.search(name) else 1
        if best is None or rank < best[0]:
            best = (rank, f"plughw:CARD={cid},DEV={dev}", f"{name.strip()} (card {num})")
    return (best[1], best[2]) if best else (None, None)


_last_status = None
def status(msg):
    global _last_status
    if msg != _last_status:
        print(f"voice: {msg}", flush=True)
        _last_status = msg


def set_live(on):
    if on == os.path.exists(LIVE_FLAG):
        return
    try:
        if on:
            open(LIVE_FLAG, "w").close()
        else:
            os.remove(LIVE_FLAG)
    except OSError:
        pass


def main():
    rec = KaldiRecognizer(Model(MODEL), RATE,
                          json.dumps(list(WORDS) + ["[unk]"]))
    rec.SetWords(True)
    while True:
        device, desc = find_mic()
        if not device:
            status("no USB mic found (voice control off until one is plugged in)")
            time.sleep(2)
            continue
        err = open(ERR_LOG, "w")
        mic = subprocess.Popen(
            [FFMPEG, "-nostdin", "-loglevel", "error", "-f", "alsa", "-i", device,
             "-ar", str(RATE), "-ac", "1", "-f", "s16le", "-"],
            stdout=subprocess.PIPE, stderr=err, env=FFMPEG_ENV)
        last = 0.0
        while True:
            data = mic.stdout.read(4000)
            if not data:
                break               # mic unplugged / ffmpeg died
            if not os.path.exists(LIVE_FLAG):
                status(f"listening on {desc}")
            set_live(True)
            if not rec.AcceptWaveform(data):
                continue
            words = json.loads(rec.Result()).get("result", [])
            # Only a lone command word counts, so TV dialogue that happens to
            # contain "next" or "back" mid-sentence doesn't change the channel.
            if len(words) != 1:
                continue
            w = words[0]
            cmd = WORDS.get(w["word"])
            if not cmd or w["conf"] < MIN_CONF:
                continue
            now = time.monotonic()
            if now - last < COOLDOWN:
                continue
            last = now
            print(f"heard '{w['word']}' ({w['conf']:.2f}) -> {cmd}", flush=True)
            send(cmd)
        set_live(False)
        mic.kill()
        mic.wait()
        err.close()
        why = [l.strip() for l in open(ERR_LOG, errors="replace") if "alsa @" in l or "Error" in l]
        status(f"can't record from {desc}" + (f": {why[0]}" if why else ""))
        time.sleep(2)               # retry until the mic is back


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        main()
    except KeyboardInterrupt:
        pass
    finally:
        set_live(False)
