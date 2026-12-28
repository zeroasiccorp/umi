import os
import random

import pytest

from siliconcompiler import Sim
from siliconcompiler.targets.dvflow_cocotb import dvflow_cocotb

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles

from cocotb_bus.drivers import BitDriver

from cocotbext.axi import AxiReadBus, AxiMasterRead, AxiResp

from cocotbext.umi.drivers.sumi_driver import SumiDriver
from cocotbext.umi.monitors.sumi_monitor import SumiMonitor
from cocotbext.umi.models.umi_memory_device import UmiMemoryDevice
from cocotbext.umi.utils import generators

from umi.adapters.axi2umi.axi2umi import AXI2UMI

from cocotb_utils import CocotbSimEnv


class Env:
    """Reusable test environment for AXI4 Full Read to UMI adapter tests."""

    def __init__(self, dut):
        self.dut = dut
        self.axi_master = None
        self.max_addr = (1 << int(self.dut.AW.value)) - 1

    async def setup(self):
        """Initialize and reset the DUT, create AXI master."""
        dut = self.dut

        # Initialize config ports
        dut.hostaddr.value = 0

        # Initialize AXI signals that cocotbext-axi may not drive
        dut.s_axi_arvalid.value = 0
        dut.s_axi_rready.value = 0

        # Initialize UMI request ready (will be driven by driver)
        dut.uhost_req_ready.value = 0

        # Initialize UMI response signals (will be driven by driver)
        dut.uhost_resp_valid.value = 0
        dut.uhost_resp_cmd.value = 0
        dut.uhost_resp_dstaddr.value = 0
        dut.uhost_resp_data.value = 0

        # Reset sequence (active-low reset)
        dut.nreset.value = 1
        await ClockCycles(dut.clk, 1)
        dut.nreset.value = 0
        await ClockCycles(dut.clk, 10)
        dut.nreset.value = 1
        await ClockCycles(dut.clk, 5)

        # Create the AXI read master
        axi_read_bus = AxiReadBus.from_prefix(dut, "s_axi")
        self.axi_master = AxiMasterRead(
            axi_read_bus,
            dut.clk,
            dut.nreset,
            reset_active_level=False
        )

        await ClockCycles(dut.clk, 5)

    def random_read_params(self, max_read_size=None):
        """Generate random address and size for a read transaction."""
        if max_read_size is None:
            max_read_size = random.choices([4096, 256, 10], weights=[10, 40, 50])[0]
        test_addr = random.randint(0, (self.max_addr - max_read_size))
        read_size = random.randint(1, max_read_size)
        return test_addr, read_size


@cocotb.test(timeout_time=10, timeout_unit="ms")
@cocotb.parametrize(
    resp_valid_gen=[None, generators.random_toggle_generator(), generators.wave_generator()],
    req_ready_gen=[None, generators.random_toggle_generator(), generators.wave_generator()],
    test_n_reads=[int(50 * float(os.getenv("RAND_TEST_LEN_SCALER", default=1)))]
)
async def basic_test(
    dut,
    test_n_reads=10,
    resp_valid_gen=None,
    req_ready_gen=None
):
    """Basic read transaction test - verify data read from memory matches expected."""

    ####################################
    # Setup test
    ####################################

    Clock(dut.clk, 1, unit="ns").start()

    env = Env(dut)
    await env.setup()

    # Create SUMI monitor for UMI request channel
    sumi_req_monitor = SumiMonitor(entity=dut, name="uhost_req", clock=dut.clk)

    # Drive UMI request ready signal
    if req_ready_gen is None:
        dut.uhost_req_ready.value = 1
    else:
        BitDriver(signal=dut.uhost_req_ready, clk=dut.clk).start(generator=req_ready_gen)

    # Create SUMI driver for UMI response channel
    sumi_resp_driver = SumiDriver(
        entity=dut, name="uhost_resp", clock=dut.clk, valid_generator=resp_valid_gen
    )

    # Create UMI memory device with driver and monitor
    umi_memory = UmiMemoryDevice(
        monitor=sumi_req_monitor,
        driver=sumi_resp_driver,
        log=dut._log
    )

    ####################################
    # Run test
    ####################################

    for i in range(test_n_reads):
        test_addr, read_size = env.random_read_params()

        # Pre-populate memory with random data
        expected_data = random.randbytes(read_size)
        umi_memory.write(test_addr, expected_data)

        dut._log.info(f"Read {i+1}/{test_n_reads}: {read_size} bytes from 0x{test_addr:08x}")
        resp = await env.axi_master.read(test_addr, read_size)

        # Verify OKAY response
        assert resp.resp == AxiResp.OKAY, f"Read {i+1} expected OKAY, got {resp.resp}"

        # Verify data matches
        read_data = bytes(resp.data)
        assert read_data == expected_data, (
            f"Read {i+1} data mismatch at 0x{test_addr:08x}: "
            f"expected {expected_data.hex()}, got {read_data.hex()}"
        )

    dut._log.info(f"All {test_n_reads} reads completed and verified successfully")
    await ClockCycles(dut.clk, 10)


@cocotb.test(timeout_time=10, timeout_unit="ms")
@cocotb.parametrize(
    resp_valid_gen=[None, generators.random_toggle_generator()],
    req_ready_gen=[None, generators.random_toggle_generator()]
)
async def overlapping_reads_test(dut, resp_valid_gen=None, req_ready_gen=None):
    """Bursts issued together, each with its own ARID, return their own data."""

    ####################################
    # Setup test
    ####################################

    Clock(dut.clk, 1, unit="ns").start()

    env = Env(dut)
    await env.setup()

    sumi_req_monitor = SumiMonitor(entity=dut, name="uhost_req", clock=dut.clk)

    if req_ready_gen is None:
        dut.uhost_req_ready.value = 1
    else:
        BitDriver(signal=dut.uhost_req_ready, clk=dut.clk).start(generator=req_ready_gen)

    sumi_resp_driver = SumiDriver(
        entity=dut, name="uhost_resp", clock=dut.clk, valid_generator=resp_valid_gen
    )

    umi_memory = UmiMemoryDevice(
        monitor=sumi_req_monitor,
        driver=sumi_resp_driver,
        log=dut._log
    )

    ####################################
    # Run test
    ####################################

    reads = []
    for i in range(8):
        addr = 0x1000 * (i + 1)
        expected_data = random.randbytes(64)
        umi_memory.write(addr, expected_data)
        # The AXI master gives each read a free ARID and checks RID and RLAST
        task = cocotb.start_soon(env.axi_master.read(addr, len(expected_data)))
        reads.append((addr, expected_data, task))

    for addr, expected_data, task in reads:
        resp = await task
        assert resp.resp == AxiResp.OKAY, f"Read of 0x{addr:x} expected OKAY, got {resp.resp}"
        assert bytes(resp.data) == expected_data, (
            f"Read of 0x{addr:x} data mismatch: "
            f"expected {expected_data.hex()}, got {bytes(resp.data).hex()}"
        )


class TbDesign(CocotbSimEnv):

    def __init__(self):
        super().__init__(
            name="tb_axird2umi",
            topmodule="axird2umi",
            files=[__file__],
            dep=[AXI2UMI()]
        )


@pytest.mark.cocotb
@pytest.mark.parametrize("simulator", ["icarus", "verilator"])
def test_axird2umi(simulator):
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
