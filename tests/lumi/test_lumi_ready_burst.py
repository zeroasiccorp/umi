import shutil
import subprocess
from pathlib import Path

import pytest

from umi.lumi import LUMI


@pytest.mark.eda
@pytest.mark.parametrize("simulator", ["icarus", "verilator"])
@pytest.mark.parametrize("iow", [64, 128])
def test_lumi_ready_burst(simulator, iow):
    tools = ("iverilog", "vvp") if simulator == "icarus" else ("verilator",)
    if any(shutil.which(tool) is None for tool in tools):
        pytest.skip(f"{simulator} not on PATH")

    top = "testbench_lumi_ready_burst"
    bench = Path(__file__).resolve().parents[2] / "umi/lumi/testbench" / f"{top}.sv"
    LUMI().write_fileset("lumi.f", fileset="rtl")

    if simulator == "icarus":
        build = ["iverilog", "-g2012", "-s", top, f"-P{top}.IOW={iow}",
                 "-o", "sim.vvp", "-f", "lumi.f", str(bench)]
        run = ["vvp", "sim.vvp"]
    else:
        build = ["verilator", "--binary", "--timing", "--top-module", top,
                 "-j", "3", "-Wno-fatal", f"-GIOW={iow}",
                 "-f", "lumi.f", str(bench)]
        run = [str(Path("obj_dir", f"V{top}").resolve())]

    result = subprocess.run(build, capture_output=True, text=True, timeout=300)
    assert result.returncode == 0, result.stdout + result.stderr

    for args in (["+no_burst"], ["+read_only"], []):
        result = subprocess.run(run + args, capture_output=True, text=True, timeout=30)
        output = result.stdout + result.stderr
        assert result.returncode == 0, output
        assert "TB PASS" in output, output
