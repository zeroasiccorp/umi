import pytest

from siliconcompiler import Sim
from siliconcompiler.targets.dvflow_cocotb import dvflow_cocotb

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge

from cocotbext.axi import AxiReadBus, AxiMasterRead

from umi.adapters.axi2umi.axi2umi import AXI2UMI
from umi.sumi import Endpoint

from cocotb_utils import CocotbSimEnv, drive_reset


async def check_read_channel(dut):
    """Every R beat belongs to a read whose AR was accepted, and has its ID."""
    accepted = []
    while True:
        await RisingEdge(dut.clk)
        if dut.s_axi_rvalid.value:
            assert accepted, "RVALID before the AR handshake"
            assert int(dut.s_axi_rid.value) == accepted[0], (
                f"RID {int(dut.s_axi_rid.value)} on a beat of the read with ID {accepted[0]}")
            if dut.s_axi_rready.value and dut.s_axi_rlast.value:
                accepted.pop(0)
        if dut.s_axi_arvalid.value and dut.s_axi_arready.value:
            accepted.append(int(dut.s_axi_arid.value))


@cocotb.test(timeout_time=10, timeout_unit="us")
@cocotb.parametrize(
    beats=[1, 4, 16],
    overlap=[False, True]
)
async def burst_read_test(dut, beats=4, overlap=False):
    """Bursts from umi_endpoint, which answers a read before it accepts it."""

    Clock(dut.clk, 1, unit="ns").start()

    dut.s_axi_arvalid.value = 0
    dut.s_axi_rready.value = 0
    await drive_reset(dut.nreset)

    axi_master = AxiMasterRead(
        AxiReadBus.from_prefix(dut, "s_axi"),
        dut.clk,
        dut.nreset,
        reset_active_level=False
    )
    # The AXI master leaves the AR fields at X until its first read
    for name in ("arid", "araddr", "arlen", "arsize", "arprot", "arqos"):
        getattr(dut, f"s_axi_{name}").value = 0
    await ClockCycles(dut.clk, 5)
    cocotb.start_soon(check_read_channel(dut))

    size = beats * len(dut.s_axi_rdata) // 8
    reads = []
    for i in range(8):
        addr = 0x1000 * (i + 1)
        task = cocotb.start_soon(axi_master.read(addr, size, arid=i))
        reads.append((addr, task))
        if not overlap:
            await task

    for addr, task in reads:
        resp = await task
        expected = b"".join(a.to_bytes(4, "little") for a in range(addr, addr + size, 4))
        assert bytes(resp.data) == expected, f"Read of 0x{addr:x} returned {bytes(resp.data).hex()}"


class TbDesign(CocotbSimEnv):

    def __init__(self):
        super().__init__(
            name="tb_axird2umi_endpoint",
            topmodule="tb_axird2umi_endpoint",
            files=[
                "adapters/axi2umi/tb_axird2umi_endpoint.v",
                __file__,
            ],
            dep=[AXI2UMI(), Endpoint()]
        )


@pytest.mark.cocotb
@pytest.mark.parametrize("simulator", ["icarus", "verilator"])
def test_axird2umi_endpoint(simulator):
    project = Sim(TbDesign())
    project.add_fileset("testbench.cocotb")

    dvflow_cocotb(
        project=project,
        trace=False,
        timescale=("1ns", "1ps"),
        seed=None
    )

    project.set_flow(f"{simulator}cocotbdvflow")

    project.run()
    project.summary()
