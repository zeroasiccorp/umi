"""Randomized self-checking testbench for umi_regif.

umi/sumi/umi_regif/testbench/tb_umi_regif.v checks umi_regif against a
byte model of the register space under random requests and random
backpressure (see its header). This runner builds it with Icarus Verilog
for a set of parameter combinations and checks the printed verdict: the
testbench ends in $finish whether it passes or not, so the exit code is
not the verdict.
"""
import shutil
import subprocess
from pathlib import Path

import pytest

REGIF = Path(__file__).resolve().parents[2] / "umi" / "sumi" / "umi_regif"
INCLUDE = Path(__file__).resolve().parents[2] / "umi" / "sumi" / "include"

_TOOLS = ("iverilog", "vvp")

pytestmark = [
    pytest.mark.eda,
    pytest.mark.skipif(any(shutil.which(t) is None for t in _TOOLS),
                       reason="Icarus Verilog (iverilog/vvp) not on PATH"),
]

# RW, DW, SAFE, GRPAW
CASES = [
    (32, 64, 1, 0),
    (32, 64, 0, 0),
    (32, 32, 1, 8),
    (16, 64, 0, 0),
    (64, 64, 1, 0),
    (64, 128, 0, 0),
    (32, 128, 0, 8),
    (32, 512, 1, 0),
]


@pytest.mark.parametrize("rw,dw,safe,grpaw", CASES,
                         ids=[f"rw{c[0]}-dw{c[1]}-safe{c[2]}-grp{c[3]}"
                              for c in CASES])
def test_regif_testbench(rw, dw, safe, grpaw, tmp_path, random_seed):
    vvp = tmp_path / "tb_umi_regif.vvp"
    params = []
    for name, value in (("RW", rw), ("DW", dw), ("SAFE", safe),
                        ("GRPAW", grpaw), ("SEED", random_seed)):
        params += ["-P", f"tb_umi_regif.{name}={value}"]
    r = subprocess.run(
        ["iverilog", "-g2005", "-I", str(INCLUDE), "-o", str(vvp), *params,
         str(REGIF / "testbench" / "tb_umi_regif.v"),
         str(REGIF / "rtl" / "umi_regif.v")],
        capture_output=True, text=True, timeout=300)
    assert r.returncode == 0, r.stdout + r.stderr

    r = subprocess.run(["vvp", "-n", str(vvp)],
                       capture_output=True, text=True, timeout=600)
    out = r.stdout + r.stderr
    assert "PASSED" in out and "ERROR" not in out, out
