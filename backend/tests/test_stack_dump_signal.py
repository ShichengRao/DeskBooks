from __future__ import annotations

import os
import signal
import subprocess
import sys
from pathlib import Path

import pytest

BACKEND_ROOT = Path(__file__).resolve().parent.parent


@pytest.mark.skipif(not hasattr(signal, "SIGUSR1"), reason="no SIGUSR1 on this platform")
def test_sigusr1_dumps_thread_stacks_and_leaves_the_process_running(tmp_path):
    # ./run.sh's watchdog sends SIGUSR1 to a worker that stopped answering.
    # Unhandled, that signal kills the process, so check both halves: the
    # stacks are printed and the process carries on. Runs in a child because
    # pytest replaces stderr here and a stray SIGUSR1 would end the test run.
    code = (
        "import os, signal\n"
        "import app.main\n"
        "os.kill(os.getpid(), signal.SIGUSR1)\n"
        "print('survived')\n"
    )
    result = subprocess.run(
        [sys.executable, "-c", code],
        capture_output=True,
        text=True,
        timeout=120,
        cwd=BACKEND_ROOT,
        env={**os.environ, "PFA_DATA_DIR": str(tmp_path)},
    )

    assert result.returncode == 0, result.stderr
    assert "survived" in result.stdout
    assert "most recent call first" in result.stderr
