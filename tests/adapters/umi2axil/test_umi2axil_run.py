import pytest

from siliconcompiler import Sim
from siliconcompiler.targets.dvflow_cocotb import dvflow_cocotb

from umi.adapters.umi2axil.umi2axil import UMI2AXIL

from cocotb_utils import CocotbSimEnv


class TbDesign(CocotbSimEnv):

    def __init__(self):
        super().__init__(
            name="tb_umi2axil",
            topmodule="umi2axil",
            files=[
                "adapters/umi2axil/test_umi2axil_basic_WR.py",
                "adapters/umi2axil/test_umi2axil_posted_write.py",
                "adapters/umi2axil/test_umi2axil_multiword.py",
                "adapters/umi2axil/test_umi2axil_unaligned.py",
                "adapters/umi2axil/test_umi2axil_error_resp.py",
                "adapters/umi2axil/test_umi2axil_backpressure.py",
                "adapters/umi2axil/test_umi2axil_random_stimulus.py",
            ],
            dep=[UMI2AXIL()]
        )


@pytest.mark.cocotb
@pytest.mark.parametrize("simulator", ["icarus", "verilator"])
def test_umi2axil(simulator, output_wave=False):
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
