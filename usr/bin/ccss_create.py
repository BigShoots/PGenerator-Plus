#!/usr/bin/env python

import argparse
import errno
import io
import json
import os
import pwd
import pty
import re
import select
import signal
import subprocess
import sys
import tempfile
import time
import traceback


ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
MENU_RE = re.compile(r"Press\s+1\s*\.\.\s*\d+", re.I)
CONTINUE_RE = re.compile(r"(press|hit).*(any )?key|press return|key to continue", re.I)
ERROR_RE = re.compile(r"(no instrument|no device|instrument.*not connected|communications failure|initialisation failed|can't open|failed)", re.I)
# ccxxmake could not open the instrument and dropped straight back to its menu
# ("Try selecting it again ?"). Nothing else in the menu handler re-issues the
# measure key for a pass that already sent it, so this has to be recognised or
# the run sits at the menu forever with no error.
OPEN_FAIL_RE = re.compile(r"opening the instrument failed", re.I)
# "Calibration failed with 'Hardware Failure' (White reference reading is out of
# tollerance)": the text in brackets is the meter driver's own reason.
CAL_FAIL_RE = re.compile(r"calibration failed with '([^']*)'(?:\s*\((.*)\))?", re.I)
# Driver errors that count as a failed open. The driver's debug trace also logs
# a first claim attempt that it then recovers from, which must not count.
DRIVER_ACCESS_RE = re.compile(r"instrument access failed|claiming usb port .*interface \d+ failed", re.I)
DRIVER_LOG_MAX_LINES = 4000
# Prompts that require the user to physically position the instrument. These
# must NOT be auto-dismissed: the i1 Pro is calibrated on its white tile and
# then aimed at the screen, and the user's button press satisfies the prompt.
PLACEMENT_RE = re.compile(
    r"place the instrument|place instrument|white reference|reflective|light trap|"
    r"place (?:the )?cap|calibration position|sensor.*calibration|"
    r"on (?:the )?(?:test|display|spot|screen)|test window|reposition|spot reading",
    re.I,
)


try:
    text_type = unicode
except NameError:
    text_type = str


def utf8_text(value):
    if isinstance(value, text_type):
        return value
    try:
        return value.decode("utf-8", "ignore")
    except Exception:
        return text_type(value)


def sanitize(text):
    text = utf8_text(text)
    text = ANSI_RE.sub("", text)
    return text.replace("\r", "\n")


def save_reference_meter(path, meter):
    # Preserve a reference recorded by Argyll and add the selected meter when omitted.
    name = " ".join(re.sub(r'["\x00-\x1f\x7f]', " ", utf8_text(meter)).split())
    if not name:
        return
    with open(path, "rb") as handle:
        profile = handle.read()
        mode = os.fstat(handle.fileno()).st_mode & 0o777

    reference = re.search(br'^REFERENCE[ \t]+"([^"\r\n]*)"[ \t]*(?=\r?$)', profile, re.M)
    if reference and reference.group(1).strip():
        return
    field = ('REFERENCE "%s"' % name).encode("utf-8")
    if reference:
        profile = profile[:reference.start()] + field + profile[reference.end():]
    else:
        header_start = profile.index(b"\n") + 1
        newline = b"\r\n" if profile[:header_start].endswith(b"\r\n") else b"\n"
        if not re.search(br'^KEYWORD[ \t]+"REFERENCE"', profile, re.M):
            field = b'KEYWORD "REFERENCE"' + newline + field
        profile = profile[:header_start] + field + newline + profile[header_start:]

    fd, temporary = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)))
    try:
        with os.fdopen(fd, "wb") as handle:
            os.fchmod(handle.fileno(), mode)
            handle.write(profile)
        os.rename(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


class Runner:
    def __init__(self, args):
        self.args = args
        self.child = None
        self.master_fd = None
        self.measure_sent = False
        self.compute_sent = False
        self.exit_sent = False
        self.last_option3 = ""
        self.line_buffer = ""
        self.cancel_requested = False
        self.last_continue = 0.0
        self.last_message = ""
        self.recent = ""
        self.setup_step_id = 0
        self.positioned = False
        self.reference_done = False
        self.target_done = False
        self.switch_sent = False
        self.target_choice_sent = False
        self.target_measure_sent = False
        self.target_measure_accepted = False
        self.current_role = "reference"
        self.driver_fd = None
        self.driver_buffer = ""
        self.driver_lines = 0

    def profile_type(self):
        return "CCMX" if self.args.format == "ccmx" else "CCSS"

    def write_state(self, status, message, **extra):
        payload = {
            "status": status,
            "message": message,
            "filename": os.path.basename(self.args.output_path),
            "format": self.args.format,
        }
        if self.args.target_comport:
            payload["target_port"] = re.sub(r"[^0-9]", "", str(self.args.target_comport))
        # Never surface raw ccxxmake text to the operator. The raw output is kept
        # in the log file for diagnostics; the state carries only curated fields.
        # Drop any 'detail' so even a stale/cached UI cannot render it.
        payload.update(dict((key, value) for key, value in extra.items() if value not in (None, "") and key != "detail"))
        tmp_path = "%s.%s.tmp" % (self.args.state_file, os.getpid())
        json_text = utf8_text(json.dumps(payload, ensure_ascii=True))
        with io.open(tmp_path, "w", encoding="utf-8") as handle:
            handle.write(json_text)
        try:
            os.chmod(tmp_path, 0o666)
        except Exception:
            pass
        try:
            user = pwd.getpwnam("pgenerator")
            os.chown(tmp_path, user.pw_uid, user.pw_gid)
        except Exception:
            pass
        os.rename(tmp_path, self.args.state_file)
        self.last_message = message

    def await_setup_step(self, step, message):
        # Race-free interactive setup step (mirrors meter_session.sh's
        # await_setup_step): publish a numbered setup state, then block until an
        # ack whose id matches the current step arrives. Stale/duplicate acks are
        # read and discarded so a click can't be lost and double-clicks are
        # no-ops. The continue-file is the ack channel (now carrying a step id).
        self.drain_driver_log()
        self.setup_step_id += 1
        sid = self.setup_step_id
        cont = self.args.continue_file
        if cont:
            try:
                os.unlink(cont)
            except Exception:
                pass
        self.write_state("setup", message, step_id=sid, step=step)
        while True:
            if self.cancel_requested:
                return
            if cont and os.path.exists(cont):
                acked = ""
                try:
                    with io.open(cont, "r", encoding="utf-8", errors="ignore") as handle:
                        acked = re.sub(r"\D", "", handle.read())
                except Exception:
                    acked = ""
                try:
                    os.unlink(cont)
                except Exception:
                    pass
                if acked == str(sid):
                    break
            time.sleep(0.2)
        # Publish a 'working' state so the wizard popup stays visible (no button)
        # with an informative message while the slow step runs -- calibration and
        # the patch sweep each take several seconds -- instead of vanishing.
        working = {
            "calibrate_tile": "Calibrating the reference meter - please wait a few seconds...",
            "calibrate_dark": "Calibrating the meter dark reference - please wait...",
            "position_screen": "Measuring the test patches - keep the meter aimed at the screen...",
            "calibrate_retry": "Re-calibrating the meter - please wait...",
            "switch_target": "Preparing the target colorimeter pass...",
        }.get(step, "Working with the meter - please wait...")
        self.write_state("running", working)

    def append_log(self, text):
        if not text:
            return
        with io.open(self.args.log_file, "a", encoding="utf-8", errors="ignore") as handle:
            handle.write(utf8_text(text))

    def drain_driver_log(self):
        # High-resolution runs read the driver's trace from its own pipe, so it
        # lands in the run log without being mistaken for a ccxxmake prompt.
        errors = []
        while self.driver_fd is not None:
            ready, _, _ = select.select([self.driver_fd], [], [], 0)
            if not ready:
                break
            try:
                chunk = os.read(self.driver_fd, 4096)
            except OSError:
                chunk = b""
            if not chunk:
                self.driver_fd = None
                break
            self.driver_buffer += sanitize(chunk.decode("utf-8", errors="ignore"))
            lines = self.driver_buffer.split("\n")
            self.driver_buffer = lines.pop()
            for line in lines:
                line = line.strip()
                if not line:
                    continue
                if self.driver_lines < DRIVER_LOG_MAX_LINES:
                    self.driver_lines += 1
                    self.append_log("[driver] %s\n" % line)
                if DRIVER_ACCESS_RE.search(line):
                    errors.append(line)
        return errors

    def calibration_failure_reason(self):
        found = CAL_FAIL_RE.findall(self.recent)
        if not found:
            return ""
        general, specific = found[-1]
        reason = (specific or general).strip().replace("tollerance", "tolerance")
        return reason.rstrip(".")

    def fail(self, message, detail=""):
        if detail:
            self.append_log("%s\n" % utf8_text(detail))
        self.write_state("error", message, detail=detail)
        return 1

    def blank_screen(self):
        # ccxxmake's last displayed patch is white; leaving it on an emissive
        # panel risks burn-in. Drive a black patch through the same patch
        # command ccxxmake used for the sweep so the run always ends on black.
        # Best-effort with a hard timeout (py2/py3 safe, no subprocess timeout=).
        if not getattr(self.args, "patch_cmd", None):
            return
        try:
            env = os.environ.copy()
            env["PG_CCSS_PATCH_SIZE"] = str(self.args.patch_size)
            env["PG_CCSS_SIGNAL_MODE"] = self.args.signal_mode
            env["PG_CCSS_MAX_LUMA"] = str(self.args.max_luma)
            env["PG_CCSS_SETTLE_SEC"] = "0"
            devnull = io.open(os.devnull, "wb")
            proc = subprocess.Popen(
                [self.args.patch_cmd, "0", "0", "0"],
                env=env, stdout=devnull, stderr=devnull,
            )
            deadline = time.time() + 10
            while time.time() < deadline and proc.poll() is None:
                time.sleep(0.1)
            if proc.poll() is None:
                try:
                    proc.kill()
                except Exception:
                    pass
        except Exception:
            pass

    def send(self, text):
        if self.master_fd is None:
            return
        data = text.encode("utf-8") if isinstance(text, text_type) else text
        os.write(self.master_fd, data)

    def terminate(self, signum=None, frame=None):
        self.cancel_requested = True
        self.write_state("cancelled", "%s creation cancelled" % self.profile_type())
        if self.child and self.child.poll() is None:
            try:
                self.child.terminate()
                self._wait_for_exit(2.0)
            except Exception:
                try:
                    self.child.kill()
                except Exception:
                    pass

    def _wait_for_exit(self, timeout_sec):
        if self.child is None:
            return None
        deadline = time.time() + timeout_sec
        while time.time() < deadline:
            returncode = self.child.poll()
            if returncode is not None:
                return returncode
            time.sleep(0.05)
        return self.child.poll()

    def handle_line(self, line):
        # Once a terminal state has been published the run is over. Later output
        # still sitting in the read buffer must not overwrite it with a stale
        # "running" message, or the operator sees the run apparently continue
        # after it has already been given up on.
        if self.cancel_requested:
            return
        text = line.strip()
        if not text:
            return
        self.recent = (self.recent + " " + text)[-800:]
        if text.startswith("3)"):
            self.last_option3 = text
        if "[Got spectrometer readings]" in text or "[Got colorimeter readings]" in text:
            if self.current_role == "target":
                self.target_done = True
            else:
                self.reference_done = True
        low = self.recent.lower()
        # ccxxmake cannot open the instrument (held by another process or a USB
        # wedge). A single failure is usually transient -- ccxxmake retries and
        # recovers -- so only give up after several CONSECUTIVE failures. Match
        # the CURRENT line (not the rolling buffer) so a stale failure isn't
        # re-counted, and the counter is reset on any real prompt (progress).
        tl = text.lower()
        # A failed open leaves ccxxmake parked at the menu. Re-arm the current
        # pass so the menu handler issues its measure key again, and give up
        # with an actionable message once the retries are spent. Checked before
        # the access-fail counter below because ccxxmake embeds the driver error
        # ("Instrument Access Failed") in this same line.
        if OPEN_FAIL_RE.search(tl):
            role_name = "target colorimeter" if self.current_role == "target" else "reference meter"
            self.open_fail_count = getattr(self, "open_fail_count", 0) + 1
            if self.open_fail_count > 2:
                self.write_state(
                    "error",
                    "Could not open the %s. Make sure it is still connected and no other measurement is running, then try again." % role_name,
                )
                self.cancel_requested = True
                try:
                    if self.child and self.child.poll() is None:
                        self.child.terminate()
                except Exception:
                    pass
                return
            if self.current_role == "target":
                self.target_measure_sent = False
                self.target_measure_accepted = False
            else:
                self.measure_sent = False
            self.positioned = False
            self.recent = ""
            self.write_state("running", "Retrying the %s. Keep it connected and in position." % role_name)
            return
        if "instrument access failed" in tl or "claiming usb port" in tl:
            self.access_fail_count = getattr(self, "access_fail_count", 0) + 1
            if self.access_fail_count >= 4:
                self.write_state(
                    "error",
                    "Could not open the selected meter. Make sure no other measurement is running and both selected meters remain connected, then try again.",
                )
                self.cancel_requested = True
                try:
                    if self.child and self.child.poll() is None:
                        self.child.terminate()
                except Exception:
                    pass
            return
        # Calibration failure: re-seat the spectro on its tile and retry. Surface
        # this BEFORE the generic continue handling so a failed cal isn't silently
        # auto-advanced into another bad reading.
        if "reading is too low" in low or "calibration failed" in low:
            role_name = "target colorimeter" if self.current_role == "target" else "reference meter"
            reason = self.calibration_failure_reason()
            message = "Calibration failed%s. Reposition the %s on its calibration reference, then click Retry." % (
                ": %s" % reason if reason else "", role_name)
            if self.args.high_resolution and self.args.format == "ccss":
                message += " If it keeps failing, cancel and create the profile without high resolution."
            self.await_setup_step("calibrate_retry", message)
            self.recent = ""
            self.send("\n")
            return
        if CONTINUE_RE.search(text):
            if PLACEMENT_RE.search(self.recent):
                # A real placement prompt means ccxxmake opened the meter and is
                # progressing, so clear any earlier transient access-fail count.
                self.access_fail_count = 0
                # Headless: no keyboard, and the instrument button isn't
                # delivered to ccxxmake's stdin. Surface a wizard step and let
                # await_setup_step inject the keypress once the operator acks.
                if (
                    "black" in low or "cover" in low or "dark" in low
                    or "light trap" in low or "cap" in low
                ):
                    subject = "target colorimeter" if self.current_role == "target" else "reference meter"
                    self.await_setup_step(
                        "calibrate_dark",
                        "Cover the %s sensor or place it on its dark reference as instructed, then click Calibrate." % subject,
                    )
                    self.recent = ""
                    self.send("\n")
                    return
                if "white reference" in low or "reflective" in low or "calibration position" in low:
                    subject = "target colorimeter" if self.current_role == "target" else "reference meter"
                    self.await_setup_step(
                        "calibrate_tile",
                        "Place the %s on its calibration reference as instructed, then click Calibrate." % subject,
                    )
                    self.recent = ""
                    self.send("\n")
                    return
                if not self.positioned:
                    # FIRST screen prompt: have the operator aim at the screen once.
                    self.positioned = True
                    subject = "target colorimeter" if self.current_role == "target" else "reference meter"
                    self.await_setup_step(
                        "position_screen",
                        "Position the %s at the center of the screen, then click Ready." % subject,
                    )
                    self.recent = ""
                    self.send("\n")
                    return
                # SUBSEQUENT "to take a reading" prompts during the patch sweep:
                # the meter is already aimed at the screen, so auto-advance so
                # ccxxmake measures the patch set without a per-patch step.
                now = time.time()
                if now - self.last_continue > 0.8:
                    self.send("\n")
                    self.last_continue = now
                return
            now = time.time()
            if now - self.last_continue > 0.8:
                self.send("\n")
                self.last_continue = now
            return
        if ERROR_RE.search(text):
            self.write_state("running", "ccxxmake reported a problem", detail=text)
            return
        lowered = text.lower()
        if "button" in lowered or "switch" in lowered:
            self.write_state("running", "Use the current meter as instructed to take the reading", detail=text)
        elif "measure" in lowered or "reading" in lowered:
            role_name = "target colorimeter" if self.current_role == "target" else "reference meter"
            self.write_state("running", "Measuring display patches with the %s" % role_name, detail=text)
        elif self.compute_sent and ("comput" in lowered or "save" in lowered):
            self.write_state("running", "Computing and saving the %s profile" % self.profile_type(), detail=text)

    def maybe_advance_menu(self, window):
        if self.cancel_requested:
            return
        if self.args.format == "ccmx" and self.switch_sent and not self.target_choice_sent:
            if re.search(r"Select device\s+1\s*-\s*\d+", window, re.I):
                target = re.sub(r"[^0-9]", "", str(self.args.target_comport or ""))
                if not re.match(r"^[1-9]$", target):
                    self.write_state("error", "The target colorimeter has no selectable Argyll port")
                    self.cancel_requested = True
                    return
                self.send(target + "\n")
                self.target_choice_sent = True
                self.current_role = "target"
                self.positioned = False
                self.recent = ""
                self.write_state("running", "Selecting the target colorimeter")
                return
        if not MENU_RE.search(window):
            return
        if not self.measure_sent:
            # Wait for the full menu to render before selecting, otherwise the
            # keystroke can land mid-redraw and the instrument open misfires.
            menu_at = window.lower().rfind("press 1")
            if menu_at < 0 or window.lower().rfind("4) exit") < menu_at:
                return
            self.send("2\n")
            self.measure_sent = True
            self.write_state(
                "running",
                "Starting the reference pass. Follow the prompts to calibrate and position the reference meter.",
            )
            return
        if self.args.format == "ccmx" and self.reference_done and not self.switch_sent:
            self.await_setup_step(
                "switch_target",
                "Reference measurements are complete. Position the target colorimeter for its pass, then click Continue.",
            )
            if self.cancel_requested:
                return
            self.send("1\n")
            self.switch_sent = True
            self.write_state("running", "Switching ccxxmake to the target colorimeter")
            return
        if self.args.format == "ccmx" and self.target_choice_sent and not self.target_measure_accepted:
            select_at = window.lower().rfind("select device")
            menu_at = window.lower().rfind("press 1")
            exit_at = window.lower().rfind("4) exit")
            if menu_at > select_at and exit_at > menu_at:
                self.send("2\n")
                self.target_measure_sent = True
                # The complete menu is on screen, so this key is accepted by
                # ccxxmake. Do not wait for PTY echo and resend it: Argyll may
                # already be waiting for the SpyderX dark-calibration prompt,
                # where an extra "2" skips or corrupts the calibration step.
                self.target_measure_accepted = True
                self.write_state(
                    "running",
                    "Starting the target colorimeter pass. Follow its calibration and positioning prompts.",
                )
            return
        ready_to_compute = self.measure_sent
        if self.args.format == "ccmx":
            ready_to_compute = self.target_done
        if ready_to_compute and not self.compute_sent and self.last_option3 and "[" not in self.last_option3:
            self.send("3\n")
            self.compute_sent = True
            self.write_state("running", "Computing and saving the %s profile" % self.profile_type())
            return
        if self.compute_sent:
            # Keep nudging Exit until ccxxmake actually quits. The first '4' can
            # be lost if it lands while ccxxmake is still writing the file,
            # leaving it parked at the menu -- the run then hangs forever on
            # 'Computing and saving the CCSS profile' even though the file was
            # already written. Re-send '4' on each menu (throttled) until it exits.
            now = time.time()
            if now - getattr(self, "last_exit_send", 0.0) > 1.5:
                self.send("4\n")
                self.last_exit_send = now
                self.exit_sent = True

    def run(self):
        self.write_state("starting", "Starting %s creation" % self.profile_type())
        with io.open(self.args.pid_file, "w", encoding="utf-8") as handle:
            handle.write(utf8_text(str(os.getpid())))

        signal.signal(signal.SIGTERM, self.terminate)
        signal.signal(signal.SIGINT, self.terminate)

        env = os.environ.copy()
        env["PG_CCSS_PATCH_SIZE"] = str(self.args.patch_size)
        env["PG_CCSS_SIGNAL_MODE"] = self.args.signal_mode
        env["PG_CCSS_MAX_LUMA"] = str(self.args.max_luma)
        env.setdefault("PG_CCSS_SETTLE_SEC", "0.8")

        ccxxmake_bin = self.args.ccxxmake_bin or env.get("PG_CCSS_CCXXMAKE_BIN") or "ccxxmake"
        if os.path.sep in ccxxmake_bin and not os.access(ccxxmake_bin, os.X_OK):
            return self.fail("Failed to launch ccxxmake", "%s is not executable" % ccxxmake_bin)

        cmd = [
            ccxxmake_bin,
            # PGenerator is headless and drives the TV via the -C patch command
            # (POST /api/pattern), so ccxxmake must not try to open an X11
            # display. "dummy" is Argyll's invisible no-op display.
            "-d",
            "dummy",
            "-t",
            self.args.disptech,
            "-C",
            self.args.patch_cmd,
            "-I",
            self.args.display_name,
            "-E",
            self.args.display_name,
        ]
        if self.args.format == "ccss":
            cmd.insert(3, "-S")
        else:
            cmd.extend(["-y", self.args.target_display_type or "l"])
        comport = re.sub(r"[^0-9]", "", str(self.args.comport or ""))
        if comport:
            cmd.extend(["-c", comport])
        if self.args.high_resolution and self.args.format == "ccss":
            # ArgyllCMS enables reconstructed high-resolution spectral sampling
            # on supported reference spectrophotometers with uppercase -H.
            # -H is a single switch for the whole interactive ccxxmake session,
            # not a per-instrument one: a CCMX run opens the target colorimeter
            # for its second pass with the same flag still set, and Argyll then
            # reports "high resolution ignored - instrument doesn't support high
            # res. mode" for a meter that can never honour it. Only the
            # single-instrument CCSS run can use it.
            cmd.append("-H")
            # High resolution adds a white tile reading with the meter's lamp.
            # Keep the driver's trace of it so a failed calibration can be
            # explained from the run log.
            cmd.extend(["-D", "2"])
            driver_log = True
        else:
            driver_log = False
        # NOTE: do NOT pass "-Y R:<rate>" here. On the i1 Pro 2 the refresh-rate
        # override puts ccxxmake into a mode where it rejects the instrument with
        # "Instrument has no CCSS capability". CCSS only captures spectral shape,
        # so the refresh lock isn't needed for it. (Verified on-device.)
        cmd.append(self.args.output_path)
        self.append_log("Command: %s\n" % " ".join([utf8_text(part) for part in cmd]))

        master_fd, slave_fd = pty.openpty()
        self.master_fd = master_fd
        try:
            self.child = subprocess.Popen(
                cmd,
                stdin=slave_fd,
                stdout=slave_fd,
                stderr=subprocess.PIPE if driver_log else slave_fd,
                env=env,
                close_fds=True,
            )
        except Exception as exc:
            os.close(slave_fd)
            return self.fail("Failed to launch ccxxmake", str(exc))
        os.close(slave_fd)
        if driver_log:
            self.driver_fd = self.child.stderr.fileno()

        window = ""
        if self.args.continue_file:
            try:
                os.unlink(self.args.continue_file)
            except Exception:
                pass
        while True:
            if self.cancel_requested:
                break
            watched = [master_fd] + ([self.driver_fd] if self.driver_fd is not None else [])
            ready, _, _ = select.select(watched, [], [], 0.25)
            for line in self.drain_driver_log():
                self.handle_line(line)
            if master_fd in ready:
                try:
                    chunk = os.read(master_fd, 4096)
                except OSError as exc:
                    # Reading a pty master raises EIO once the child has closed
                    # its end. That is what ccxxmake exiting normally looks like
                    # here, and it can arrive before the exit status does, so it
                    # is the end of output, not a failure. The exit status and
                    # the output file decide the result below.
                    if exc.errno == errno.EIO or (self.child and self.child.poll() is not None):
                        break
                    return self.fail("ccxxmake I/O failed", str(exc))
                if not chunk:
                    break
                text = sanitize(chunk.decode("utf-8", errors="ignore"))
                self.append_log(text)
                self.line_buffer += text
                window = (window + text)[-4000:]
                while "\n" in self.line_buffer:
                    line, self.line_buffer = self.line_buffer.split("\n", 1)
                    self.handle_line(line)
                # ccxxmake's interactive prompts (e.g. "Place instrument on test
                # window. ... any other key to continue:") end with ':' and NO
                # trailing newline, so they never reach handle_line above and the
                # wizard step never fires (the run gets stuck after calibration).
                # When the pending buffer holds such a prompt, process it once.
                # ccxxmake is now blocked waiting for input and won't emit more
                # until we respond, so consuming the buffer is safe and avoids
                # re-processing the same prompt on the next read.
                if self.line_buffer.strip() and CONTINUE_RE.search(self.line_buffer):
                    pending = self.line_buffer
                    self.line_buffer = ""
                    self.handle_line(pending)
            # Run menu navigation every iteration, not only when new output
            # arrives. Once ccxxmake is parked at the menu (e.g. after a
            # successful save) it emits nothing more, so the Exit retry must
            # still fire here -- otherwise the run hangs forever on
            # 'Computing and saving the CCSS profile' even though the file is done.
            self.maybe_advance_menu(window)
            if self.child.poll() is not None and master_fd not in ready:
                break

        try:
            returncode = 0 if self.child is None else self._wait_for_exit(5.0)
        except Exception:
            returncode = self.child.poll() if self.child else 1
        self.drain_driver_log()
        if self.cancel_requested:
            return 1
        if returncode == 0 and os.path.isfile(self.args.output_path):
            try:
                save_reference_meter(self.args.output_path, self.args.reference_meter)
            except (OSError, ValueError) as exc:
                return self.fail("Could not save the reference meter in the profile", utf8_text(exc))
            self.write_state("complete", "%s profile created and selected" % self.profile_type(), filename=os.path.basename(self.args.output_path))
            return 0

        detail = self.last_message or "ccxxmake failed to create a %s profile" % self.profile_type()
        if os.path.isfile(self.args.log_file):
            try:
                with io.open(self.args.log_file, "r", encoding="utf-8", errors="ignore") as handle:
                    lines = [line.strip() for line in handle.readlines() if line.strip() and not line.startswith("[driver] ")]
                if lines:
                    detail = lines[-1]
            except Exception:
                pass
        if returncode not in (None, 0):
            detail = "ccxxmake exited with status %s: %s" % (returncode, detail)
        # Surface only a curated message to the operator; keep the raw ccxxmake
        # output in `detail` for the log/diagnostics (the UI does not show it).
        self.write_state(
            "error",
            "%s creation failed. Make sure the selected meters and their calibration references are connected, then try again." % self.profile_type(),
            detail=detail,
        )
        return 1


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--state-file", required=True)
    parser.add_argument("--pid-file", required=True)
    parser.add_argument("--log-file", required=True)
    parser.add_argument("--patch-cmd", required=True)
    parser.add_argument("--output-path", required=True)
    parser.add_argument("--format", choices=["ccss", "ccmx"], default="ccss")
    parser.add_argument("--disptech", required=True)
    parser.add_argument("--display-name", required=True)
    parser.add_argument("--reference-meter", default="")
    parser.add_argument("--signal-mode", default="sdr")
    parser.add_argument("--max-luma", default="1000")
    parser.add_argument("--patch-size", default="18")
    parser.add_argument("--refresh-rate", default="")
    parser.add_argument("--ccxxmake-bin", default="")
    parser.add_argument("--high-resolution", action="store_true")
    parser.add_argument("--comport", default="")
    parser.add_argument("--target-comport", default="")
    parser.add_argument("--target-label", default="target colorimeter")
    parser.add_argument("--target-display-type", default="l")
    parser.add_argument("--continue-file", default="")
    args = parser.parse_args()

    runner = Runner(args)
    try:
        return runner.run()
    except Exception as exc:
        runner.append_log(traceback.format_exc())
        runner.write_state("error", "Meter profile create helper crashed", detail=utf8_text(exc))
        return 1
    finally:
        # Always leave the panel on black (burn-in safety) regardless of how
        # the run ended: complete, cancelled, failed, or crashed.
        runner.blank_screen()
        try:
            os.unlink(args.pid_file)
        except OSError:
            pass


if __name__ == "__main__":
    sys.exit(main())
