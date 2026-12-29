#!/usr/bin/env python3
"""Run the ReleaseFast TUI System Monitor in isolated POSIX terminals."""

import argparse
import codecs
import contextlib
import fcntl
import json
import os
import pathlib
import pty
import re
import select
import signal
import struct
import subprocess
import tempfile
import termios
import time
import tty


@contextlib.contextmanager
def monitor(binary, cols, rows, ignore_hup=False, setup_data=None, args=(), *,
            invalid_stdin=False, stalled_output=False, deny_reopen=False, env_extra=None):
    master, slave = pty.openpty()
    original = termios.tcgetattr(slave)
    permissions = None
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        with tempfile.TemporaryDirectory() as data:
            if setup_data is not None:
                setup_data(pathlib.Path(data))
            env = dict(
                os.environ,
                TERM="xterm-256color",
                XDG_CONFIG_HOME=data,
                XDG_DATA_HOME=data,
                XDG_STATE_HOME=data,
            )
            if env_extra:
                env.update(env_extra)
            previous = signal.getsignal(signal.SIGHUP)
            if ignore_hup:
                signal.signal(signal.SIGHUP, signal.SIG_IGN)
            try:
                if stalled_output:
                    fill_output(slave)
                if deny_reopen:
                    permissions = os.fstat(slave).st_mode & 0o777
                    os.fchmod(slave, 0)
                child = subprocess.Popen(
                    [binary, *args], stdin=subprocess.DEVNULL if invalid_stdin else slave,
                    stdout=slave, stderr=slave, env=env,
                )
            finally:
                if ignore_hup:
                    signal.signal(signal.SIGHUP, previous)
            try:
                yield child, master, slave, original
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait()
    finally:
        if permissions is not None:
            os.fchmod(slave, permissions)
        os.close(master)
        os.close(slave)


def read_until(child, master, marker, timeout=10):
    deadline = time.monotonic() + timeout
    data = bytearray()
    while time.monotonic() < deadline:
        if select.select([master], [], [], 0.05)[0]:
            data.extend(os.read(master, 65536))
            if marker in data:
                return bytes(data)
        elif child.poll() is not None:
            break
    raise AssertionError(f"Missing terminal marker {marker!r}; child status {child.poll()}")


def test_start_and_quit(binary):
    with monitor(binary, 80, 24, ignore_hup=True) as (child, master, slave, original):
        read_until(child, master, b"System Monitor")
        child.send_signal(signal.SIGHUP)
        child.send_signal(signal.SIGPIPE)
        os.write(master, b"\x03")
        read_until(child, master, b"\x1b[?1049l")
        assert child.wait(timeout=5) == 0
        assert termios.tcgetattr(slave) == original


def test_termination_with_stalled_output(binary):
    with monitor(binary, 300, 120) as (child, master, slave, original):
        read_until(child, master, b"\x1b[?1049h")
        # The initial full-size frame exceeds the PTY output buffer. Stop
        # reading and let the presentation reach that backpressure.
        time.sleep(0.15)
        child.send_signal(signal.SIGTERM)
        assert child.wait(timeout=2) == 128 + signal.SIGTERM
        assert termios.tcgetattr(slave) == original


def wait_exit(child, timeout):
    """Return the exit status, or None while the child is still running."""
    try:
        return child.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        return None


def fill_output(slave):
    """Fill the output queue without changing the child's blocking stderr."""
    filling = os.open(os.ttyname(slave), os.O_WRONLY | os.O_NONBLOCK | os.O_NOCTTY)
    try:
        for chunk in (b"x" * 4096, b"x"):
            for _ in range(256):
                try:
                    os.write(filling, chunk)
                except BlockingIOError:
                    break
            else:
                raise AssertionError("Failed to fill the PTY output buffer")
    finally:
        os.close(filling)


def test_typed_quit_with_stalled_output(binary, app_id="dev.oriel.SystemMonitor"):
    paths = []
    with monitor(binary, 300, 120, setup_data=paths.append) as (child, master, slave, original):
        read_until(child, master, b"\x1b[?1049h")
        fill_output(slave)
        os.write(master, b"\x03")
        status = wait_exit(child, 4)
        assert status == 1, f"Unexpected status with output stalled: {status}"
        assert termios.tcgetattr(slave) == original
        log = paths[0] / app_id / "app.log"
        assert b"terminal screen not restored" in log.read_bytes()


def test_delayed_restore_discards_terminal_input(binary):
    with monitor(binary, 120, 40) as (child, master, slave, original):
        read_until(child, master, b"\x1b[?2026l")
        fill_output(slave)
        # Leave some mouse input in the kernel queue after the reader sees quit.
        os.write(master, b"\x03" + b"\x1b[<35;4;4M" * 30)
        time.sleep(0.25)
        read_until(child, master, b"\x1b[?1049l")
        assert wait_exit(child, 4) == 0
        assert termios.tcgetattr(slave) == original
        # Inspect pending input without flushing it when switching back to raw.
        tty.setraw(slave, termios.TCSANOW)
        try:
            assert not select.select([slave], [], [], 0.05)[0], "Mouse input leaked to the next reader"
        finally:
            termios.tcsetattr(slave, termios.TCSANOW, original)


def test_typed_quit_leaves_once_output_resumes(binary):
    with monitor(binary, 300, 120) as (child, master, slave, original):
        read_until(child, master, b"\x1b[?1049h")
        time.sleep(0.15)
        # Keys sharing the read with the quit are decoded before it.
        os.write(master, b"x\x1b[A\x03")
        read_until(child, master, b"\x1b[?1049l", timeout=2)
        assert wait_exit(child, 5) == 0
        assert termios.tcgetattr(slave) == original


def send(master, data, timeout=4):
    """Write input without blocking on a full kernel queue: the kernel's
    queue holds about 4 KiB, so a longer paste waits for the app to read."""
    flags = fcntl.fcntl(master, fcntl.F_GETFL)
    fcntl.fcntl(master, fcntl.F_SETFL, flags | os.O_NONBLOCK)
    data = memoryview(data)
    deadline = time.monotonic() + timeout
    while data:
        if time.monotonic() > deadline:
            raise AssertionError(f"the app stopped reading input with {len(data)} bytes unsent")
        select.select([], [master], [], 0.05)
        try:
            sent = os.write(master, data)
        except BlockingIOError:
            continue
        data = data[sent:]
    fcntl.fcntl(master, fcntl.F_SETFL, flags)


def pending(master):
    return struct.unpack("I", fcntl.ioctl(master, termios.FIONREAD, struct.pack("I", 0)))[0]


def test_typed_quit_behind_full_staging(binary):
    # Cover both growth beyond the initial 4 KiB and yielding at the 1 MiB
    # ceiling. The terminal never drains the blocked output in either case.
    for size in (5_000, (1 << 20) + 50_000):
        with monitor(binary, 300, 120) as (child, master, slave, original):
            read_until(child, master, b"\x1b[?1049h")
            time.sleep(0.15)
            send(master, b"\x1f" * size + b"\x03", timeout=20)
            assert wait_exit(child, 4) == 1, f"Unexpected exit after {size} input bytes"
            assert termios.tcgetattr(slave) == original


def test_stalled_input_kept_in_order(binary):
    with monitor(binary, 300, 120) as (child, master, slave, original):
        read_until(child, master, b"Live")
        time.sleep(1.5)
        assert pending(master) > 0, "no frame was waiting; the stall did not happen"
        # A long ignored paste and then a key, all read after the stall.
        send(master, b"\x1f" * 5000 + b"p")
        read_until(child, master, b"All processes")
        os.write(master, b"\x03")
        read_until(child, master, b"\x1b[?1049l")
        assert wait_exit(child, 5) == 0
        assert termios.tcgetattr(slave) == original


def test_typed_quit_interrupts_split_sequence(binary):
    with monitor(binary, 300, 120) as (child, master, slave, original):
        read_until(child, master, b"\x1b[?1049h")
        time.sleep(0.15)
        # The escape sequence begins at the end of one 64-byte read. Let it
        # stage while output is still stalled; a single Ctrl+C must interrupt it.
        send(master, b"\x1f" * 62 + b"\x1b[<0;5")
        assert wait_exit(child, 0.1) is None
        send(master, b"\x03")
        assert wait_exit(child, 4) == 1
        assert termios.tcgetattr(slave) == original


def text_position(data, label):
    """Find the printable label relative to the last absolute cursor move."""
    prefix = data[:data.index(label)]
    moves = list(re.finditer(rb"\x1b\[(\d+);(\d+)H", prefix))
    anchor = moves[-1]
    text = re.sub(rb"\x1b\[[0-?]*[ -/]*[@-~]", b"", prefix[anchor.end():])
    return int(anchor[2]) + len(text.decode("utf8")), int(anchor[1])


def test_held_click(binary):
    with monitor(binary, 180, 62) as (child, master, slave, original):
        frame = read_until(child, master, b"Settings")
        if b"Live" not in frame:
            read_until(child, master, b"Live")
        x, y = text_position(frame, b"Settings")
        os.write(master, f"\x1b[<0;{x};{y}M".encode())
        end = time.monotonic() + 1.5
        while time.monotonic() < end:
            if select.select([master], [], [], 0.05)[0]:
                os.read(master, 65536)
        os.write(master, f"\x1b[<0;{x};{y}m".encode())
        read_until(child, master, b"Summary tiles")
        os.write(master, b"\x03")
        read_until(child, master, b"\x1b[?1049l")
        assert child.wait(timeout=5) == 0
        assert termios.tcgetattr(slave) == original


def test_slow_reader_recovers(binary):
    with monitor(binary, 300, 120) as (child, master, slave, original):
        read_until(child, master, b"Live")
        os.write(master, b"p")
        time.sleep(3)
        assert child.poll() is None
        read_until(child, master, b"All processes")
        os.write(master, b"\x03")
        read_until(child, master, b"\x1b[?1049l")
        assert child.wait(timeout=5) == 0
        assert termios.tcgetattr(slave) == original


class Terminal:
    """Minimal CSI screen buffer for verifying rendered terminal layout."""

    def __init__(self, cols, rows):
        self.resize(cols, rows)
        self.pending = ""

    def resize(self, cols, rows):
        self.cols, self.rows = cols, rows
        self.grid = [[" "] * cols for _ in range(rows)]
        self.x, self.y = 0, 0

    def feed(self, chunk):
        data = self.pending + chunk
        pos = 0
        while pos < len(data):
            char = data[pos]
            if char == "\x1b":
                seq = re.match(r"\x1b\[([0-?]*)([ -/]*)?([@-~])", data[pos:])
                if not seq:
                    self.pending = data[pos:]
                    return
                args, _, cmd = seq.groups()
                if cmd == "H":
                    values = args.split(";")
                    self.y, self.x = (int(a or "1") - 1 for a in (values + ["1"])[:2])
                if cmd == "K" and args == "2" and 0 <= self.y < self.rows:
                    self.grid[self.y] = [" "] * self.cols
                if cmd == "J" and args == "2":
                    self.grid = [[" "] * self.cols for _ in range(self.rows)]
                pos += len(seq[0])
                continue
            if char >= " " and 0 <= self.x < self.cols and 0 <= self.y < self.rows:
                self.grid[self.y][self.x] = char
                self.x += 1
            pos += 1
        self.pending = ""

    def plain(self):
        return "\n".join("".join(row).rstrip() for row in self.grid)


def test_process_actions_safe_cancel(binary):
    """Verify action-column alignment and Escape cancellation without sending SIGTERM
    or logging live process arguments."""

    def write_settings(root):
        cfg = root / "dev.oriel.SystemMonitor"
        cfg.mkdir()
        (cfg / "oriel-settings.json").write_text(
            json.dumps(
                {
                    "shown": [False, False, False, False, False, False, False, True],
                    "show_gpu": False,
                    "applications_view": False,
                }
            )
        )

    for width, height in ((80, 32), (120, 40), (180, 62)):
        screen = Terminal(width, height)
        decoder = codecs.getincrementaldecoder("utf-8")("strict")
        wire = bytearray()
        with monitor(binary, width, height, setup_data=write_settings) as (child, master, slave, original):
            def wait_for(check, timeout=10):
                deadline = time.monotonic() + timeout
                while time.monotonic() < deadline:
                    if child.poll() is not None:
                        raise AssertionError(f"Monitor exited early at {width}x{height}: {child.poll()}")
                    if select.select([master], [], [], 0.05)[0]:
                        chunk = os.read(master, 65536)
                        wire.extend(chunk)
                        screen.feed(decoder.decode(chunk))
                        if wire.endswith(b"\x1b[?2026l") and check(screen.plain()):
                            return
                raise AssertionError(f"Timed out waiting for process table state at {width}x{height}")

            wait_for(lambda text: bool(re.search(r"(?m)^\s*\d+\s+\S", text)) and "Processes" in text)
            lines = screen.plain().splitlines()
            headers = [row for row in lines if re.search(r"\bActions\s*$", row)]
            with_pids = [(i, line) for i, line in enumerate(lines, 1) if re.match(r"^\s*\d+\s+\S", line)]
            matched = [(i, line) for i, line in with_pids if "Terminate⋯" in line]
            heading_x = headers[0].find("Actions") if headers else -1
            label_x = [line.index("Terminate⋯") for _, line in matched]
            assert heading_x >= 0, f"Actions heading clipped at {width}x{height}"
            assert len(matched) == len(with_pids) and len(matched) >= 1, (
                f"Action buttons missing at {width}x{height}: {len(matched)}/{len(with_pids)} rows"
            )
            if width * 8 >= 840:
                assert all(abs((x + 5) - (heading_x + 3)) <= 1 for x in label_x), (
                    f"Heading ({heading_x}) and actions ({sorted(set(label_x))}) misaligned at {width}x{height}"
                )
            else:
                assert all(x <= heading_x + 3 < x + 10 for x in label_x), (
                    f"Compact heading ({heading_x}) outside action column ({sorted(set(label_x))}) at {width}x{height}"
                )
            row, line = matched[0]
            pid = re.match(r"^\s*(\d+)", line)[1]
            col = line.index("Terminate⋯") + 1
            os.write(master, f"\x1b[<0;{col};{row}M\x1b[<0;{col};{row}m".encode())
            wait_for(lambda text: "Send SIGTERM?" in text and f"PID {pid}" in text)
            # Cancel with Escape; never confirm or send SIGTERM to any monitored process.
            os.write(master, b"\x1b")
            wait_for(lambda text: "Send SIGTERM?" not in text)
            os.write(master, b"\x03")
            read_until(child, master, b"\x1b[?1049l")
            assert child.wait(timeout=5) == 0
            assert termios.tcgetattr(slave) == original


def test_breakout_controls(binary):
    """Verify Breakout Settings sliders, select, and clean restoration."""
    cols, rows = 120, 40
    screen = Terminal(cols, rows)
    decoder = codecs.getincrementaldecoder("utf-8")("strict")
    with monitor(binary, cols, rows) as (child, master, slave, original):
        def receive(predicate, timeout=10):
            deadline = time.monotonic() + timeout
            while time.monotonic() < deadline:
                if select.select([master], [], [], 0.025)[0]:
                    screen.feed(decoder.decode(os.read(master, 65536)))
                elif child.poll() is not None:
                    break
                elif predicate(screen.plain()):
                    # The paused game redraws on input. Let the current frame
                    # finish and the presenter drain that input before clicking
                    # a control in the replacement frame.
                    return
            raise AssertionError(f"Timed out waiting for Breakout state; child status {child.poll()}")

        def click(col, row):
            os.write(master, f"\x1b[<0;{col};{row}M\x1b[<0;{col};{row}m".encode())

        def click_label(label):
            for row, line in enumerate(screen.plain().splitlines(), 1):
                if label in line:
                    click(line.index(label) + 1, row)
                    return
            raise AssertionError(f"Missing Breakout label {label!r}")

        def value(label, expected):
            return re.compile(re.escape(label) + r"\s+" + str(expected) + r"\s*$", re.M)

        receive(lambda text: "Settings" in text)
        click_label("Settings")
        receive(
            lambda text: "Balls per launch" in text
            and "Brick rows" in text
            and "Zig (the app draws" in text
        )
        sliders = [
            (i, line.index("◉") + 1)
            for i, line in enumerate(screen.plain().splitlines(), 1)
            if "◉" in line and "───" in line
        ]
        assert len(sliders) == 2, f"Expected 2 Breakout sliders, found {len(sliders)}"
        assert "▾" in screen.plain(), "Missing Breakout select indicator"
        first, second = sliders
        click(first[1], first[0])
        os.write(master, b"\x1b[C")
        receive(lambda text: value("Balls per launch", 2).search(text))
        click(second[1], second[0])
        os.write(master, b"\x1b[F")
        receive(lambda text: value("Brick rows", 12).search(text))
        os.write(master, b"\x1b[H")
        receive(lambda text: value("Brick rows", 2).search(text))
        click_label("Zig (the app draws")
        os.write(master, b"\x1b[B")
        receive(lambda text: "Zig (the app draws" in text)
        click_label("Done")
        receive(lambda text: "Balls per launch" not in text)
        os.write(master, b"\x03")
        read_until(child, master, b"\x1b[?1049l")
        assert child.wait(timeout=5) == 0
        assert termios.tcgetattr(slave) == original


def read_all(child, master, timeout=10):
    deadline = time.monotonic() + timeout
    data = bytearray()
    while time.monotonic() < deadline:
        if select.select([master], [], [], 0.05)[0]:
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            data.extend(chunk)
        elif child.poll() is not None:
            # Drain any buffered bytes left in the PTY after child exit.
            while select.select([master], [], [], 0.02)[0]:
                try:
                    chunk = os.read(master, 65536)
                except OSError:
                    break
                if not chunk:
                    break
                data.extend(chunk)
            break
    return bytes(data)


def test_fatal_setup_failure(binary):
    """Verify a genuine fatal presenter setup failure cleans up the alternate
    screen, prints its diagnostic afterwards, exits non-zero, and restores
    terminal modes."""
    with monitor(binary, 80, 24) as (child, master, slave, original):
        output = read_all(child, master, timeout=10)
        status = wait_exit(child, 5)
        assert status == 1, f"Expected exit status 1 on fatal setup failure, got {status}"
        enter_idx = output.find(b"\x1b[?1049h")
        leave_idx = output.find(b"\x1b[?1049l")
        diag = b"oriel: MissingZigUiDriver"
        diag_idx = output.find(diag)
        assert enter_idx != -1, f"Missing alternate-screen enter sequence in {output!r}"
        assert leave_idx != -1, f"Missing alternate-screen leave sequence in {output!r}"
        assert enter_idx < leave_idx, "Alternate-screen leave appeared before enter"
        assert diag_idx != -1, f"Missing fatal diagnostic {diag!r} in {output!r}"
        assert leave_idx < diag_idx, (
            f"Fatal diagnostic appeared before alternate-screen cleanup "
            f"(leave={leave_idx}, diag={diag_idx})"
        )
        assert termios.tcgetattr(slave) == original


def test_worker_failure_with_stalled_output(binary):
    with tempfile.TemporaryDirectory() as gate_dir:
        gate = pathlib.Path(gate_dir) / "release-worker"
        paths = []
        with monitor(binary, 120, 40, setup_data=paths.append, args=(gate,)) as (child, master, slave, original):
            read_until(child, master, b"\x1b[?2026l")
            fill_output(slave)
            gate.touch(exist_ok=False)
            os.write(master, b"\x03")
            assert wait_exit(child, 4) == 1, "Background failure kept the session alive"
            assert termios.tcgetattr(slave) == original
            log = paths[0] / "dev.oriel.TuiSetupFailureFixture" / "app.log"
            assert b"background task failed: ExpectedWorkerFailure" in log.read_bytes()


def test_denied_command_with_stalled_output(binary):
    with tempfile.TemporaryDirectory() as directory:
        gate = pathlib.Path(directory) / "dispatch-denied-command"
        reply = pathlib.Path(directory) / "received-forbidden"
        paths = []
        with monitor(binary, 120, 40, setup_data=paths.append, args=(gate, reply)) as (child, master, slave, original):
            read_until(child, master, b"\x1b[?2026l")
            fill_output(slave)
            gate.touch(exist_ok=False)
            deadline = time.monotonic() + 2
            while not reply.exists() and child.poll() is None and time.monotonic() < deadline:
                time.sleep(0.02)
            assert reply.exists(), "Denied command failed to reply while stderr was full"
            os.write(master, b"\x03")
            assert wait_exit(child, 4) == 1
            assert termios.tcgetattr(slave) == original
            log = paths[0] / "dev.oriel.TuiSetupFailureFixture" / "app.log"
            assert b'blocked command "fixture:denied"' in log.read_bytes()


def test_setup_diagnostic_before_entry(binary):
    diagnostic = b"terminal presenter: InteractiveTerminalRequired"
    for stalled in (False, True):
        paths = []
        with monitor(binary, 80, 24, setup_data=paths.append, invalid_stdin=True, stalled_output=stalled) as (
            child, master, slave, original,
        ):
            if not stalled:
                read_until(child, master, diagnostic)
            assert wait_exit(child, 3) == 1, "Setup error did not exit while stderr was full"
            assert termios.tcgetattr(slave) == original
            log = paths[0] / "dev.oriel.TuiSetupFailureFixture" / "app.log"
            assert diagnostic in log.read_bytes()


def test_setup_diagnostic_when_terminal_cannot_reopen(binary):
    if os.geteuid() == 0:
        print("Skipping PTY reopen failure test because root can reopen the device")
        return
    diagnostic = b"terminal presenter: TerminalScreenUnavailable"
    for stalled in (False, True):
        paths = []
        with monitor(binary, 80, 24, setup_data=paths.append, stalled_output=stalled, deny_reopen=True) as (
            child, master, slave, original,
        ):
            if not stalled:
                read_until(child, master, diagnostic)
            assert wait_exit(child, 3) == 1, "Inherited terminal stderr blocked setup failure"
            assert termios.tcgetattr(slave) == original
            log = paths[0] / "dev.oriel.TuiSetupFailureFixture" / "app.log"
            assert diagnostic in log.read_bytes()


def test_diagnostic_helper_is_reaped(binary, reporter_probe):
    if os.geteuid() == 0:
        print("Skipping delayed reporter test because root can reopen the device")
        return
    with tempfile.TemporaryDirectory() as directory:
        marker = pathlib.Path(directory) / "reporter-pid"
        env = {"LD_PRELOAD": str(reporter_probe), "ORIEL_REPORTER_PROBE": str(marker)}
        with monitor(binary, 80, 24, deny_reopen=True, env_extra=env) as (child, master, slave, original):
            assert wait_exit(child, 3) == 1
            assert marker.exists(), "The reporter never reached its injected delay"
            (reporter,) = struct.unpack("i", marker.read_bytes())
            assert not pathlib.Path(f"/proc/{reporter}").exists(), "Reporter outlived the app"
            assert b"TerminalScreenUnavailable" not in read_all(child, master, 0.5)
            assert termios.tcgetattr(slave) == original


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=pathlib.Path)
    parser.add_argument("--breakout", type=pathlib.Path, default=None)
    parser.add_argument("--failure-fixture", type=pathlib.Path, default=None)
    parser.add_argument("--reporter-probe", type=pathlib.Path, default=None)
    args = parser.parse_args()
    if args.reporter_probe is not None and args.failure_fixture is None:
        parser.error("--reporter-probe requires --failure-fixture")
    if args.reporter_probe is not None and os.geteuid() == 0:
        parser.error("--reporter-probe requires an unprivileged user for the PTY permission tests")
    binary = args.binary.resolve(strict=True)
    test_start_and_quit(binary)
    test_termination_with_stalled_output(binary)
    test_typed_quit_with_stalled_output(binary)
    test_delayed_restore_discards_terminal_input(binary)
    test_typed_quit_leaves_once_output_resumes(binary)
    test_held_click(binary)
    test_typed_quit_behind_full_staging(binary)
    test_stalled_input_kept_in_order(binary)
    test_typed_quit_interrupts_split_sequence(binary)
    test_slow_reader_recovers(binary)
    test_process_actions_safe_cancel(binary)
    if args.breakout is not None:
        breakout = args.breakout.resolve(strict=True)
        test_typed_quit_with_stalled_output(breakout, "dev.oriel.Breakout")
        test_breakout_controls(breakout)
    if args.failure_fixture is not None:
        failure_fixture = args.failure_fixture.resolve(strict=True)
        test_fatal_setup_failure(failure_fixture)
        test_worker_failure_with_stalled_output(failure_fixture)
        test_denied_command_with_stalled_output(failure_fixture)
        test_setup_diagnostic_before_entry(failure_fixture)
        test_setup_diagnostic_when_terminal_cannot_reopen(failure_fixture)
        if args.reporter_probe is not None:
            test_diagnostic_helper_is_reaped(failure_fixture, args.reporter_probe.resolve(strict=True))
    print(
        "Startup, inherited signals, held click, paused output, SIGTERM, typed quit under backpressure, "
        "quit behind 4 KiB of staged input, ordered stalled input, quit interrupting a split sequence, "
        "delayed display recovery, queued input discard, safe process-action dialog cancel"
        + (", Breakout controls" if args.breakout is not None else "")
        + (", setup and background failure diagnostics, forbidden command reply" if args.failure_fixture is not None else "")
        + (", diagnostic helper reaping" if args.reporter_probe is not None else "")
        + " and restoration passed."
    )


if __name__ == "__main__":
    main()
