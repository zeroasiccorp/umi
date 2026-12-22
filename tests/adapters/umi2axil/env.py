# Owns the driver, monitors, AXI-Lite memory and scoreboard for UMI to
# AXI-Lite adapter tests, and provides the reference model of the requests
# and responses the adapter produces.

import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge

from cocotb_bus.scoreboard import Scoreboard
from cocotbext.axi import AxiLiteBus, AxiLiteRam

from cocotbext.umi.drivers.sumi_driver import SumiDriver
from cocotbext.umi.monitors.sumi_monitor import SumiMonitor
from cocotbext.umi.sumi import SumiTransaction, SumiCmdType, SumiCmd

from cocotb_utils import drive_reset


def random_pause(probability=0.3):
    """Pause generator for cocotbext-axi channels."""
    while True:
        yield random.random() < probability


def make_request(opcode, da, sa, size, length, data=None, eom=1, **fields):
    """Build a UMI request. Extra CMD fields (qos, prot, eof, ex, u, hostid)
    are passed through as keyword arguments."""
    nbytes = (length + 1) << size
    if opcode == SumiCmdType.UMI_REQ_READ:
        # A read request carries no data (and may ask for more than the bus)
        data = b""
    elif data is None:
        data = bytes(nbytes)
    return SumiTransaction(
        cmd=SumiCmd.from_fields(
            cmd_type=int(opcode),
            size=size,
            len=length,
            eom=eom,
            **fields
        ),
        da=da,
        sa=sa,
        data=bytes(data[:nbytes]),
    )


def split_pieces(da, size, length, bus_bytes):
    """Pieces (byte offset, byte count) a request is split into: at every
    bus width boundary (umi_fifoflex SPLIT=1, README 4.1.1)."""
    total = (length + 1) << size
    pieces = []
    offset = 0
    while offset < total:
        addr = da + offset
        count = min(total - offset, bus_bytes - (addr % bus_bytes))
        pieces.append((offset, count))
        offset += count
    return pieces


class UMI2AXILEnv:

    def __init__(
        self,
        dut,
        clk_period_ns=10,
        mem_size=2**16,
        umi_valid_gen=None,
        axi_pause=False,
        axi_ram=True,
    ):
        self.dut = dut
        self.clk_period_ns = clk_period_ns
        self.mem_size = mem_size

        self.data_width = int(dut.DW.value)
        self.addr_width = int(dut.AW.value)
        self.bus_bytes = self.data_width // 8

        self.clk = dut.clk
        self.nreset = dut.nreset

        self.expected_responses = []
        # Expected AXI beats, checked by axi_checker()
        self.expected_aw = []
        self.expected_w = []
        self.expected_ar = []

        # Reference memory, updated in request order (adapter is in order)
        self.model = bytearray(mem_size)

        self.sumi_driver = SumiDriver(
            entity=dut,
            name="udev_req",
            clock=self.clk,
            bus_separator="_",
            valid_generator=umi_valid_gen,
        )

        self.sumi_monitor = SumiMonitor(
            entity=dut,
            name="udev_resp",
            clock=self.clk,
            bus_separator="_"
        )

        self.ram = None
        if axi_ram:
            self.ram = AxiLiteRam(
                AxiLiteBus.from_prefix(dut, "axi"),
                self.clk,
                self.nreset,
                reset_active_level=False,
                size=mem_size,
            )
            if axi_pause:
                for channel in (self.ram.write_if.aw_channel,
                                self.ram.write_if.w_channel,
                                self.ram.write_if.b_channel,
                                self.ram.read_if.ar_channel,
                                self.ram.read_if.r_channel):
                    channel.set_pause_generator(random_pause())

        self.scoreboard = Scoreboard(dut, fail_immediately=True)
        self.scoreboard.add_interface(monitor=self.sumi_monitor, expected_output=self.expected_responses)

    async def start(self):
        self.dut.udev_resp_ready.value = 0
        await drive_reset(self.nreset, self.clk_period_ns)
        Clock(self.clk, self.clk_period_ns, unit="ns").start()
        self.axi_checker_task = None
        if self.ram is not None:
            self.axi_checker_task = cocotb.start_soon(self.axi_checker())
        await ClockCycles(self.clk, 10)

    async def axi_checker(self):
        """Compare every AXI-Lite address and write data beat with the model."""
        dut = self.dut
        while True:
            await RisingEdge(self.clk)
            if int(dut.axi_awvalid.value) and int(dut.axi_awready.value):
                assert self.expected_aw, "unexpected AXI write address beat"
                exp = self.expected_aw.pop(0)
                got = (int(dut.axi_awaddr.value), int(dut.axi_awprot.value))
                assert got == exp, f"AW beat: expected (addr, prot) {exp}, got {got}"
            if int(dut.axi_wvalid.value) and int(dut.axi_wready.value):
                assert self.expected_w, "unexpected AXI write data beat"
                exp_strb, exp_data = self.expected_w.pop(0)
                strb = int(dut.axi_wstrb.value)
                assert strb == exp_strb, f"W beat: expected wstrb 0x{exp_strb:x}, got 0x{strb:x}"
                mask = 0
                for i in range(self.bus_bytes):
                    if strb & (1 << i):
                        mask |= 0xFF << (8 * i)
                data = int(dut.axi_wdata.value) & mask
                assert data == exp_data, f"W beat: expected wdata 0x{exp_data:x}, got 0x{data:x}"
            if int(dut.axi_arvalid.value) and int(dut.axi_arready.value):
                assert self.expected_ar, "unexpected AXI read address beat"
                exp = self.expected_ar.pop(0)
                got = (int(dut.axi_araddr.value), int(dut.axi_arprot.value))
                assert got == exp, f"AR beat: expected (addr, prot) {exp}, got {got}"

    def expect(self, req, err=0):
        """Record the AXI beats, model memory update and UMI responses that
        request req is expected to produce. Returns the responses."""
        cmd = req.cmd
        opcode = int(cmd.cmd_type)
        size = int(cmd.size)
        length = int(cmd.len)
        da = int(req.da)
        sa = int(req.sa)
        prot = int(cmd.prot)

        pieces = split_pieces(da, size, length, self.bus_bytes)
        responses = []
        for idx, (offset, count) in enumerate(pieces):
            addr = da + offset
            lane = addr % self.bus_bytes
            last = idx == len(pieces) - 1

            if opcode == SumiCmdType.UMI_REQ_READ:
                self.expected_ar.append((addr, prot))
                resp_type = SumiCmdType.UMI_RESP_READ
                data = bytes(self.model[addr:addr + count])
            else:
                chunk = req.data[offset:offset + count]
                self.expected_aw.append((addr, prot))
                self.expected_w.append((((1 << count) - 1) << lane,
                                        int.from_bytes(chunk, "little") << (8 * lane)))
                self.model[addr:addr + count] = chunk
                resp_type = SumiCmdType.UMI_RESP_WRITE
                data = bytes(count)

            if opcode == SumiCmdType.UMI_REQ_POSTED:
                continue

            responses.append(SumiTransaction(
                cmd=SumiCmd.from_fields(
                    cmd_type=int(resp_type),
                    size=size,
                    len=(count >> size) - 1,
                    qos=int(cmd.qos),
                    prot=prot,
                    eom=int(cmd.eom) & int(last),
                    eof=int(cmd.eof),
                    ex=int(cmd.ex),
                    u=err,
                    hostid=int(cmd.hostid),
                ),
                # Response dstaddr is the (split) request srcaddr
                da=sa + offset,
                sa=None,
                data=data,
                addr_width=self.addr_width,
            ))
        self.expected_responses.extend(responses)
        return responses

    async def send(self, req, err=0):
        """Queue req on the UMI device port and its expected results."""
        self.expect(req, err)
        await self.sumi_driver.send(req)

    async def wait_done(self, max_cycles=100000):
        """Wait until every expected response and AXI beat was seen."""
        for _ in range(max_cycles):
            if not (self.expected_responses or self.expected_aw or self.expected_w or self.expected_ar):
                break
            await RisingEdge(self.clk)
        assert not self.expected_responses, f"{len(self.expected_responses)} responses never arrived"
        assert not (self.expected_aw or self.expected_w or self.expected_ar), "AXI beats never seen"
        await ClockCycles(self.clk, 10)

    def check_memory(self):
        """Compare the whole AXI memory with the reference model."""
        got = self.ram.read(0, self.mem_size)
        if got != bytes(self.model):
            for addr in range(self.mem_size):
                if got[addr] != self.model[addr]:
                    raise AssertionError(
                        f"memory mismatch at 0x{addr:x}: expected 0x{self.model[addr]:02x}, got 0x{got[addr]:02x}"
                    )
