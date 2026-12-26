# SPDX-License-Identifier: Apache-2.0

from pathlib import Path
import shutil
import subprocess

import pytest


@pytest.mark.eda
@pytest.mark.parametrize("packets,stall_at", [(2, 0), (3, 0), (4, 1)])
@pytest.mark.parametrize("response", [0, 1])
@pytest.mark.parametrize("stall", [0, 1, 3])
def test_lumi_rx_ready_stall(tmp_path, packets, stall_at, response, stall):
    """Preserve every byte in a merged burst across output backpressure."""
    iverilog = shutil.which("iverilog")
    vvp = shutil.which("vvp")
    if not iverilog or not vvp:
        pytest.skip("Icarus Verilog is required")

    root = Path(__file__).resolve().parents[1]
    umi = root / "umi"
    top = "testbench_lumi_rx_ready_stall"
    output = tmp_path / "rx_ready_stall.vvp"
    subprocess.run([
        iverilog, "-g2012", "-s", top,
        "-I", str(umi / "sumi/include"),
        "-o", str(output),
        f"-P{top}.IOW=64", f"-P{top}.DW=128",
        f"-P{top}.PACKETS={packets}", f"-P{top}.RESPONSE={response}",
        f"-P{top}.STALL={stall}", f"-P{top}.STALL_AT={stall_at}",
        str(umi / "lumi/testbench" / f"{top}.sv"),
        str(umi / "lumi/rtl/lumi_rx_ready.v"),
        str(umi / "sumi/umi_unpack/rtl/umi_unpack.v"),
        str(umi / "sumi/umi_decode/rtl/umi_decode.v"),
    ], check=True, timeout=30)
    subprocess.run([vvp, str(output)], check=True, timeout=30)
