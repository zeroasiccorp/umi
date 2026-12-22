import pytest

from siliconcompiler import Sim
from siliconcompiler.targets.dvflow_cocotb import dvflow_cocotb

from umi.adapters.axil2umi.axil2umi import AXIL2UMI

from cocotb_utils import CocotbSimEnv


class TbDesign(CocotbSimEnv):

    def __init__(self):
        super().__init__(
            name="tb_axil2umi",
            topmodule="axil2umi",
            files=[
                "adapters/axil2umi/test_axil2umi_basic.py",
                "adapters/axil2umi/test_axil2umi_strobes.py",
                "adapters/axil2umi/test_axil2umi_error_resp.py",
                "adapters/axil2umi/test_axil2umi_backpressure.py",
                "adapters/axil2umi/test_axil2umi_random_stimulus.py",
            ],
            dep=[AXIL2UMI()]
        )


@pytest.mark.cocotb
@pytest.mark.parametrize("simulator", ["icarus", "verilator"])
def test_axil2umi(simulator, output_wave=False):
    project = Sim(TbDesign())
    project.add_fileset("testbench.cocotb")

    dvflow_cocotb(
        project=project,
        trace=output_wave,
        timescale=("1ns", "1ps"),
        seed=None
    )

    project.set_flow(f"{simulator}cocotbdvflow")

    project.run()
    project.summary()
