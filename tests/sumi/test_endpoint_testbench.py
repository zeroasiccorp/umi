"""Randomized self-checking testbench for umi_endpoint.

umi/sumi/umi_endpoint/testbench/tb_umi_endpoint.v checks umi_endpoint
against a byte model of the memory behind it under random requests (reads
of any length and alignment, write packets crossing bus words, atomics)
and random backpressure (see its header). This runner builds it with
Icarus Verilog for a set of parameter combinations and checks the printed
verdict: the testbench ends in $finish whether it passes or not, so the
exit code is not the verdict.
"""
import shutil
import subprocess
from pathlib import Path

import pytest

SUMI = Path(__file__).resolve().parents[2] / "umi" / "sumi"
INCLUDE = SUMI / "include"

_TOOLS = ("iverilog", "vvp")

pytestmark = [
    pytest.mark.eda,
    pytest.mark.skipif(any(shutil.which(t) is None for t in _TOOLS),
                       reason="Icarus Verilog (iverilog/vvp) not on PATH"),
]

# DW
CASES = [8, 32, 64, 128, 256]


@pytest.mark.parametrize("dw", CASES, ids=[f"dw{c}" for c in CASES])
def test_endpoint_testbench(dw, tmp_path, random_seed):
    vvp = tmp_path / "tb_umi_endpoint.vvp"
    params = []
    for name, value in (("DW", dw), ("SEED", random_seed)):
        params += ["-P", f"tb_umi_endpoint.{name}={value}"]
    libs = []
    for block in ("umi_endpoint", "umi_unpack", "umi_pack", "umi_decode",
                  "umi_exclusive"):
        libs += ["-y", str(SUMI / block / "rtl")]
    r = subprocess.run(
        ["iverilog", "-g2005", "-I", str(INCLUDE), "-o", str(vvp), *params,
         *libs, str(SUMI / "umi_endpoint" / "testbench" / "tb_umi_endpoint.v")],
        capture_output=True, text=True, timeout=300)
    assert r.returncode == 0, r.stdout + r.stderr

    r = subprocess.run(["vvp", "-n", str(vvp)],
                       capture_output=True, text=True, timeout=900)
    out = r.stdout + r.stderr
    assert "PASSED" in out and "ERROR" not in out, out
