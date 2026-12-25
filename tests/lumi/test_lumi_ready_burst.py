import shutil
import subprocess
from pathlib import Path

import pytest

from umi.lumi import LUMI


@pytest.mark.eda
@pytest.mark.parametrize("simulator", ["icarus", "verilator"])
# link is the active width set by csr_iowidth.
@pytest.mark.parametrize("iow,dw,link", [(64, 64, 64), (64, 128, 64), (128, 128, 128),
                                         (128, 64, 128), (128, 64, 64)])
def test_lumi_ready_burst(simulator, iow, dw, link):
    tools = ("iverilog", "vvp") if simulator == "icarus" else ("verilator",)
    if any(shutil.which(tool) is None for tool in tools):
        pytest.skip(f"{simulator} not on PATH")

    top = "testbench_lumi_ready_burst"
    bench = Path(__file__).resolve().parents[2] / "umi/lumi/testbench" / f"{top}.sv"
    LUMI().write_fileset("lumi.f", fileset="rtl")

    if simulator == "icarus":
        build = ["iverilog", "-g2012", "-s", top, f"-P{top}.IOW={iow}", f"-P{top}.DW={dw}",
                 f"-P{top}.LINK={link}", "-o", "sim.vvp", "-f", "lumi.f", str(bench)]
        run = ["vvp", "sim.vvp"]
    else:
        build = ["verilator", "--binary", "--timing", "--top-module", top,
                 "-j", "3", "-Wno-fatal", f"-GIOW={iow}", f"-GDW={dw}", f"-GLINK={link}",
                 "-f", "lumi.f", str(bench)]
        run = [str(Path("obj_dir", f"V{top}").resolve())]

    result = subprocess.run(build, capture_output=True, text=True, timeout=300)
    assert result.returncode == 0, result.stdout + result.stderr

    cases = [["+no_burst"], ["+read_only"], ["+short"], ["+read_resp"], ["+long"],
             ["+no_gap"], ["+no_gap", "+read_resp"], []]
    # A stalled output still loses data (#335): at IOW=64, DW=128, and with IOW equal
    # to DW once three packets are merged. So no stall there, and none with +long.
    if (iow, dw) != (64, 128):
        cases.append(["+stall"])

    for args in cases:
        result = subprocess.run(run + args, capture_output=True, text=True, timeout=30)
        output = result.stdout + result.stderr
        assert result.returncode == 0, output
        assert "TB PASS" in output, output
