import copy
import os
import random

import pytest

from siliconcompiler import Sim
from siliconcompiler.targets.dvflow_cocotb import dvflow_cocotb

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles

from cocotb_bus.drivers import BitDriver

from cocotbext.axi import AxiWriteBus, AxiMasterWrite, AxiResp, AxiBurstType
from cocotbext.axi.axi_channels import (
    AxiAWSource, AxiWSource, AxiBSink, AxiAWTransaction, AxiWTransaction
)

from cocotbext.umi.sumi import SumiCmdType, SumiTransaction
from cocotbext.umi.drivers.sumi_driver import SumiDriver
from cocotbext.umi.monitors.sumi_monitor import SumiMonitor
from cocotbext.umi.models.umi_memory_device import UmiMemoryDevice
from cocotbext.umi.utils import generators

from umi.adapters.axi2umi.axi2umi import AXI2UMI

from cocotb_utils import CocotbSimEnv


class ErrorInjectingUmiMemoryDevice(UmiMemoryDevice):
    """
    UmiMemoryDevice that can inject errors into write responses.

    Error injection is controlled by:
    - error_rate: Probability (0.0-1.0) of injecting an error on any response
    - error_addresses: Set of addresses that always trigger errors
    - error_code: The error code to inject (default SLVERR=2)
    """

    def __init__(
        self,
        monitor: SumiMonitor,
        driver: SumiDriver,
        log=None,
        error_rate: float = 0.0,
        error_addresses: set = None,
        error_code: int = 2  # SLVERR
    ):
        # Don't call super().__init__ yet - we need to set up error config first
        self.error_rate = error_rate
        self.error_addresses = error_addresses or set()
        self.error_code = error_code
        self.injected_errors = []  # Track which transactions got errors

        # Now call parent init (which sets up the callback)
        super().__init__(monitor, driver, log)

    def _should_inject_error(self, address: int) -> bool:
        """Determine if this transaction should have an error injected."""
        if address in self.error_addresses:
            return True
        if self.error_rate > 0 and random.random() < self.error_rate:
            return True
        return False

    def _handle_write(self, transaction: SumiTransaction, send_response: bool = True):
        """Handle a write request, optionally injecting errors into response."""
        dstaddr = int(transaction.da)
        data = transaction.data
        data_size = transaction.cmd.total_bytes()

        if self.log:
            self.log.info(
                f"MEM WRITE: addr=0x{dstaddr:08x} size={data_size} "
                f"data={data[:data_size].hex()}"
            )

        # Always write to memory (even if we'll return an error)
        for i in range(data_size):
            self.memory[dstaddr + i] = data[i]

        if send_response:
            inject_error = self._should_inject_error(dstaddr)

            resp_cmd = copy.deepcopy(transaction.cmd)
            resp_cmd.cmd_type.from_int(SumiCmdType.UMI_RESP_WRITE)
            resp_cmd.u.from_int(self.error_code if inject_error else 0)

            if inject_error:
                self.injected_errors.append((dstaddr, self.error_code))
                if self.log:
                    self.log.info(f"INJECTING ERROR: addr=0x{dstaddr:08x} err={self.error_code}")

            resp = SumiTransaction(
                cmd=resp_cmd,
                da=int(transaction.sa),
                sa=int(transaction.da),
                data=transaction.data,
                addr_width=transaction._addr_width
            )
            self.driver.append(resp)


class Env:
    """Reusable test environment for AXI4 Full to UMI adapter tests."""

    def __init__(self, dut):
        self.dut = dut
        self.axi_master = None
        self.max_addr = (1 << int(self.dut.AW.value)) - 1

    async def setup(self, create_master=True):
        """Initialize and reset the DUT, create AXI master unless the test drives the channels itself."""
        dut = self.dut

        # Initialize config ports
        dut.hostaddr.value = 0

        # Initialize AXI signals that cocotbext-axi may not drive
        dut.s_axi_wid.value = 0
        dut.s_axi_awvalid.value = 0
        dut.s_axi_wvalid.value = 0
        dut.s_axi_bready.value = 0

        # Initialize UMI request ready (will be driven by driver)
        dut.uhost_req_ready.value = 0

        # Initialize UMI response signals (will be driven by driver)
        dut.uhost_resp_valid.value = 0
        dut.uhost_resp_cmd.value = 0
        dut.uhost_resp_dstaddr.value = 0
        dut.uhost_resp_srcaddr.value = 0
        dut.uhost_resp_data.value = 0

        # Reset sequence (active-low reset)
        dut.nreset.value = 1
        await ClockCycles(dut.clk, 1)
        dut.nreset.value = 0
        await ClockCycles(dut.clk, 10)
        dut.nreset.value = 1
        await ClockCycles(dut.clk, 5)

        if not create_master:
            return

        # Create the AXI write master
        axi_write_bus = AxiWriteBus.from_prefix(dut, "s_axi")
        self.axi_master = AxiMasterWrite(
            axi_write_bus,
            dut.clk,
            dut.nreset,
            reset_active_level=False
        )

        await ClockCycles(dut.clk, 5)

    def random_write_params(self, max_write_size=None):
        """Generate random address and data for a write transaction."""
        if max_write_size is None:
            max_write_size = random.choices([4096, 256, 10], weights=[10, 40, 50])[0]
        test_addr = random.randint(0, (self.max_addr - max_write_size))
        write_size = random.randint(1, max_write_size)
        test_data = random.randbytes(write_size)
        return test_addr, test_data


@cocotb.test(timeout_time=10, timeout_unit="ms")
@cocotb.parametrize(
    resp_valid_gen=[None, generators.random_toggle_generator(), generators.wave_generator()],
    req_ready_gen=[None, generators.random_toggle_generator(), generators.wave_generator()],
    test_n_writes=[int(50 * float(os.getenv("RAND_TEST_LEN_SCALER", default=1)))]
)
async def basic_test(
    dut,
    test_n_writes=10,
    resp_valid_gen=None,
    req_ready_gen=None
):
    """Basic write transaction test - verify data reaches memory."""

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

    for i in range(test_n_writes):
        test_addr, test_data = env.random_write_params()

        dut._log.info(f"Write {i+1}/{test_n_writes}: {len(test_data)} bytes to 0x{test_addr:08x}")
        resp = await env.axi_master.write(test_addr, test_data)

        # Verify OKAY response
        assert resp.resp == AxiResp.OKAY, f"Write {i+1} expected OKAY, got {resp.resp}"

        # Verify data in memory
        read_back = umi_memory.read(test_addr, len(test_data))
        assert read_back == test_data, (
            f"Write {i+1} data mismatch at 0x{test_addr:08x}: "
            f"expected {test_data.hex()}, got {read_back.hex()}"
        )

    dut._log.info(f"All {test_n_writes} writes completed and verified successfully")
    await ClockCycles(dut.clk, 10)


@cocotb.test(timeout_time=10, timeout_unit="ms")
@cocotb.parametrize(
    resp_valid_gen=[None, generators.random_toggle_generator()],
    test_n_writes=[int(50 * float(os.getenv("RAND_TEST_LEN_SCALER", default=1)))]
)
async def fixed_burst_test(
    dut,
    test_n_writes=10,
    resp_valid_gen=None
):
    """Test FIXED burst - all beats write to the same address."""

    ####################################
    # Setup test
    ####################################

    Clock(dut.clk, 1, unit="ns").start()

    env = Env(dut)
    await env.setup()

    # Create SUMI monitor for UMI request channel
    sumi_req_monitor = SumiMonitor(entity=dut, name="uhost_req", clock=dut.clk)
    dut.uhost_req_ready.value = 1

    # Create SUMI driver for UMI response channel
    sumi_resp_driver = SumiDriver(
        entity=dut, name="uhost_resp", clock=dut.clk, valid_generator=resp_valid_gen
    )

    # Create UMI memory device
    umi_memory = UmiMemoryDevice(
        monitor=sumi_req_monitor, driver=sumi_resp_driver, log=dut._log
    )

    ####################################
    # Run test
    ####################################

    bus_size = int(dut.DW.value) // 8

    for i in range(test_n_writes):
        # Generate multi-beat write (2-4 beats) to test FIXED behavior
        num_beats = random.randint(2, 4)
        write_size = bus_size * num_beats
        test_addr = random.randint(0, (env.max_addr - bus_size) // bus_size) * bus_size
        test_data = random.randbytes(write_size)

        # Clear memory at test address before write
        umi_memory.write(test_addr, bytes(bus_size))

        dut._log.info(f"FIXED write {i+1}/{test_n_writes}: {num_beats} beats to 0x{test_addr:08x}")
        resp = await env.axi_master.write(test_addr, test_data, burst=AxiBurstType.FIXED)

        assert resp.resp == AxiResp.OKAY, f"Write {i+1} expected OKAY, got {resp.resp}"

        # With FIXED burst, all beats write to the same address
        # Only the last beat's data should remain in memory
        last_beat_data = test_data[-bus_size:]
        read_back = umi_memory.read(test_addr, bus_size)

        assert read_back == last_beat_data, (
            f"FIXED burst {i+1}: expected last beat data {last_beat_data.hex()}, "
            f"got {read_back.hex()}"
        )

    dut._log.info(f"All {test_n_writes} FIXED burst writes verified successfully")
    await ClockCycles(dut.clk, 10)


@cocotb.test(timeout_time=10, timeout_unit="ms")
@cocotb.parametrize(
    error_rate=[0.5, 1.0],
    error_code=[2, 3],
    resp_valid_gen=[None, generators.random_toggle_generator()],
    test_n_writes=[int(50 * float(os.getenv("RAND_TEST_LEN_SCALER", default=1)))]
)
async def error_injection_test(
    dut,
    error_rate=0.5,
    error_code=2,
    test_n_writes=10,
    resp_valid_gen=None
):
    """Test error injection - verify UMI errors propagate to AXI BRESP."""
    expected_resp = AxiResp(error_code)

    ####################################
    # Setup test
    ####################################

    Clock(dut.clk, 1, unit="ns").start()

    env = Env(dut)
    await env.setup()

    # Create SUMI monitor for UMI request channel
    sumi_req_monitor = SumiMonitor(entity=dut, name="uhost_req", clock=dut.clk)
    dut.uhost_req_ready.value = 1

    # Create SUMI driver for UMI response channel
    sumi_resp_driver = SumiDriver(
        entity=dut, name="uhost_resp", clock=dut.clk, valid_generator=resp_valid_gen
    )

    # Create error-injecting memory device
    umi_memory = ErrorInjectingUmiMemoryDevice(
        monitor=sumi_req_monitor,
        driver=sumi_resp_driver,
        log=dut._log,
        error_rate=error_rate,
        error_code=error_code
    )

    ####################################
    # Run test
    ####################################

    ok_count = 0
    err_count = 0

    for i in range(test_n_writes):
        test_addr, test_data = env.random_write_params()

        errors_before = len(umi_memory.injected_errors)
        resp = await env.axi_master.write(test_addr, test_data)
        errors_after = len(umi_memory.injected_errors)

        error_injected = errors_after > errors_before

        if error_injected:
            assert resp.resp == expected_resp, (
                f"Write {i+1}: error injected but got {resp.resp.name}, expected {expected_resp.name}"
            )
            err_count += 1
        else:
            assert resp.resp == AxiResp.OKAY, (
                f"Write {i+1}: no error injected but got {resp.resp.name}, expected OKAY"
            )
            ok_count += 1

    dut._log.info(f"Completed {test_n_writes} writes: {ok_count} OKAY, {err_count} errors")
    await ClockCycles(dut.clk, 10)


@cocotb.test(timeout_time=10, timeout_unit="ms")
@cocotb.parametrize(
    burst=[AxiBurstType.INCR, AxiBurstType.FIXED],
    error_rate=[0.0, 0.5],
    resp_valid_gen=[None, generators.random_toggle_generator()],
    req_ready_gen=[None, generators.random_toggle_generator()],
    test_n_writes=[int(50 * float(os.getenv("RAND_TEST_LEN_SCALER", default=1)))]
)
async def sparse_strobe_test(
    dut,
    burst=AxiBurstType.INCR,
    error_rate=0.0,
    test_n_writes=10,
    resp_valid_gen=None,
    req_ready_gen=None
):
    """Test write beats with arbitrary strobes, including non-contiguous."""

    ####################################
    # Setup test
    ####################################

    Clock(dut.clk, 1, unit="ns").start()

    env = Env(dut)
    await env.setup(create_master=False)

    # AxiMasterWrite only produces contiguous strobes, so drive the channels directly
    axi_write_bus = AxiWriteBus.from_prefix(dut, "s_axi")
    aw_source = AxiAWSource(axi_write_bus.aw, dut.clk, dut.nreset, reset_active_level=False)
    w_source = AxiWSource(axi_write_bus.w, dut.clk, dut.nreset, reset_active_level=False)
    b_sink = AxiBSink(axi_write_bus.b, dut.clk, dut.nreset, reset_active_level=False)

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

    # Create error-injecting memory device
    umi_memory = ErrorInjectingUmiMemoryDevice(
        monitor=sumi_req_monitor,
        driver=sumi_resp_driver,
        log=dut._log,
        error_rate=error_rate
    )

    # Count UMI write requests
    umi_writes = []
    sumi_req_monitor.add_callback(umi_writes.append)

    ####################################
    # Run test
    ####################################

    bus_size = int(dut.DW.value) // 8
    strb_max = (1 << bus_size) - 1
    max_beats = 4
    page_size = 4096
    expected_umi_writes = 0

    for i in range(test_n_writes):
        num_beats = random.randint(1, max_beats)

        # Bus-aligned address, burst kept inside one 4KB page
        test_addr = (
            random.randint(0, env.max_addr // page_size - 1) * page_size
            + random.randrange(0, page_size - max_beats * bus_size + 1, bus_size)
        )

        # Bytes without a strobe must keep their old value
        mem_size = bus_size if burst == AxiBurstType.FIXED else bus_size * num_beats
        expected = bytearray(random.randbytes(mem_size))
        umi_memory.write(test_addr, bytes(expected))

        dut._log.info(f"Write {i+1}/{test_n_writes}: {num_beats} beats to 0x{test_addr:08x}")

        aw = AxiAWTransaction()
        aw.awid = i & 0xFF
        aw.awaddr = test_addr
        aw.awlen = num_beats - 1
        aw.awsize = bus_size.bit_length() - 1
        aw.awburst = burst
        await aw_source.send(aw)

        errors_before = len(umi_memory.injected_errors)

        for beat in range(num_beats):
            strb = random.choice([random.randint(0, strb_max), 0, strb_max, 0x5 << 4, 0xD])
            data = random.randbytes(bus_size)

            # One UMI write per contiguous run of strobe bytes
            expected_umi_writes += bin(strb & ~(strb << 1)).count("1")

            beat_offset = 0 if burst == AxiBurstType.FIXED else beat * bus_size
            for lane in range(bus_size):
                if (strb >> lane) & 1:
                    expected[beat_offset + lane] = data[lane]

            w = AxiWTransaction()
            w.wdata = int.from_bytes(data, "little")
            w.wstrb = strb
            w.wlast = int(beat == num_beats - 1)
            await w_source.send(w)

        b = await b_sink.recv()

        error_injected = len(umi_memory.injected_errors) > errors_before
        expected_resp = AxiResp.SLVERR if error_injected else AxiResp.OKAY
        assert int(b.bresp) == expected_resp, (
            f"Write {i+1} expected {expected_resp.name}, got {int(b.bresp)}"
        )
        assert int(b.bid) == i & 0xFF, f"Write {i+1} expected BID {i & 0xFF}, got {int(b.bid)}"

        assert len(umi_writes) == expected_umi_writes, (
            f"Write {i+1} expected {expected_umi_writes} UMI writes in total, got {len(umi_writes)}"
        )

        # Verify data in memory
        read_back = umi_memory.read(test_addr, mem_size)
        assert read_back == bytes(expected), (
            f"Write {i+1} data mismatch at 0x{test_addr:08x}: "
            f"expected {bytes(expected).hex()}, got {read_back.hex()}"
        )

    dut._log.info(f"All {test_n_writes} sparse strobe writes verified successfully")
    await ClockCycles(dut.clk, 10)


class TbDesign(CocotbSimEnv):

    def __init__(self):
        super().__init__(
            name="tb_axiwr2umi",
            topmodule="axiwr2umi",
            files=[__file__],
            dep=[AXI2UMI()]
        )


@pytest.mark.cocotb
@pytest.mark.parametrize("simulator", ["icarus", "verilator"])
def test_axiwr2umi(simulator):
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
