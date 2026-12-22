# Owns the AXI-Lite master, the UMI monitor/driver pair and the UMI memory
# device model for AXI-Lite to UMI adapter tests.

import random

from cocotb.clock import Clock
from cocotb.triggers import ClockCycles

from cocotb_bus.drivers import BitDriver
from cocotbext.axi import AxiLiteBus, AxiLiteMaster

from cocotbext.umi.drivers.sumi_driver import SumiDriver
from cocotbext.umi.monitors.sumi_monitor import SumiMonitor
from cocotbext.umi.sumi import SumiTransaction, SumiCmdType, SumiCmd

from cocotb_utils import drive_reset


def random_pause(probability=0.3):
    """Pause generator for cocotbext-axi channels."""
    while True:
        yield random.random() < probability


class UmiDevice:
    """UMI memory device on the adapter's host port. Answers every request
    with a single response (the adapter accepts one response per request),
    with ERR from err_fn(request). Every request is kept in self.requests."""

    def __init__(self, env):
        self.env = env
        self.memory = {}
        self.requests = []
        self.err_fn = lambda req: 0
        env.req_monitor.add_callback(self._on_request)

    def read(self, addr, length):
        return bytes(self.memory.get(addr + i, 0) for i in range(length))

    def write(self, addr, data):
        for i, byte in enumerate(data):
            self.memory[addr + i] = byte

    def _on_request(self, req):
        self.requests.append(req)
        opcode = int(req.cmd.cmd_type)
        da = int(req.da)
        nbytes = req.cmd.total_bytes()
        err = self.err_fn(req)

        resp_cmd = SumiCmd.from_int(int(req.cmd))
        resp_cmd.u.from_int(err)
        if opcode == SumiCmdType.UMI_REQ_WRITE:
            # The monitor keeps at most one bus width of data
            self.write(da, req.data[:nbytes])
            resp_cmd.cmd_type.from_int(int(SumiCmdType.UMI_RESP_WRITE))
            data = b""
        elif opcode == SumiCmdType.UMI_REQ_READ:
            resp_cmd.cmd_type.from_int(int(SumiCmdType.UMI_RESP_READ))
            data = self.read(da, nbytes)
        else:
            raise AssertionError(f"unexpected UMI opcode 0x{opcode:02x} from axil2umi")

        self.env.resp_driver.append(SumiTransaction(
            cmd=resp_cmd,
            da=int(req.sa),
            sa=None,
            data=data,
            addr_width=self.env.addr_width,
        ))


class AXIL2UMIEnv:

    def __init__(
        self,
        dut,
        clk_period_ns=10,
        chipid=0x0123,
        local_routing=0xBEEF,
        resp_valid_gen=None,
        req_ready_gen=None,
        axi_pause=False,
    ):
        self.dut = dut
        self.clk_period_ns = clk_period_ns

        self.data_width = int(dut.DW.value)
        self.addr_width = int(dut.AW.value)
        self.idw = int(dut.IDW.value)
        self.bus_bytes = self.data_width // 8

        self.clk = dut.clk
        self.nreset = dut.nreset

        self.set_ids(chipid, local_routing)

        dut.axi_awvalid.value = 0
        dut.axi_wvalid.value = 0
        dut.axi_bready.value = 0
        dut.axi_arvalid.value = 0
        dut.axi_rready.value = 0
        dut.uhost_req_ready.value = 0
        dut.uhost_resp_valid.value = 0

        self.req_ready_gen = req_ready_gen

        self.master = AxiLiteMaster(
            AxiLiteBus.from_prefix(dut, "axi"),
            self.clk,
            self.nreset,
            reset_active_level=False,
        )
        if axi_pause:
            for channel in (self.master.write_if.aw_channel,
                            self.master.write_if.w_channel,
                            self.master.write_if.b_channel,
                            self.master.read_if.ar_channel,
                            self.master.read_if.r_channel):
                channel.set_pause_generator(random_pause())

        self.req_monitor = SumiMonitor(entity=dut, name="uhost_req", clock=self.clk, bus_separator="_")
        self.resp_driver = SumiDriver(
            entity=dut,
            name="uhost_resp",
            clock=self.clk,
            bus_separator="_",
            valid_generator=resp_valid_gen,
        )
        self.device = UmiDevice(self)

    def set_ids(self, chipid, local_routing):
        self.chipid = chipid
        self.local_routing = local_routing
        self.dut.chipid.value = chipid
        self.dut.local_routing.value = local_routing

    def expected_srcaddr(self):
        """srcaddr formed by the adapter: chipid in the 24 bits above the
        16-bit local_routing field, which sits at [39:24]."""
        return ((self.chipid << 40) | (self.local_routing << 24)) & ((1 << self.addr_width) - 1)

    async def start(self):
        await drive_reset(self.nreset, self.clk_period_ns)
        Clock(self.clk, self.clk_period_ns, unit="ns").start()
        if self.req_ready_gen is None:
            self.dut.uhost_req_ready.value = 1
        else:
            BitDriver(signal=self.dut.uhost_req_ready, clk=self.clk).start(generator=self.req_ready_gen)
        await ClockCycles(self.clk, 10)

    def check_request(self, req, opcode, dstaddr, length, prot=0, data=None):
        """Check every field of one UMI request formed by the adapter."""
        cmd = req.cmd
        assert int(cmd.cmd_type) == opcode, f"opcode 0x{int(cmd.cmd_type):x}, expected 0x{opcode:x}"
        assert int(cmd.size) == 0, f"SIZE {int(cmd.size)}, expected 0"
        assert int(cmd.len) == length, f"LEN {int(cmd.len)}, expected {length}"
        assert int(cmd.prot) == prot, f"PROT {int(cmd.prot)}, expected {prot}"
        assert int(cmd.eom) == 1, "EOM not set"
        for field in ("qos", "eof", "ex", "u", "hostid"):
            assert int(getattr(cmd, field)) == 0, f"{field} {int(getattr(cmd, field))}, expected 0"
        assert int(req.da) == dstaddr, f"dstaddr 0x{int(req.da):x}, expected 0x{dstaddr:x}"
        assert int(req.sa) == self.expected_srcaddr(), (
            f"srcaddr 0x{int(req.sa):x}, expected 0x{self.expected_srcaddr():x}"
        )
        if data is not None:
            assert req.data[:len(data)] == data, f"data {req.data.hex()}, expected {data.hex()}"

    async def write_raw(self, addr, data, strb, prot=0):
        """One AXI-Lite write beat with an explicit WSTRB. Returns BRESP.
        Must not overlap with master.write()."""
        write_if = self.master.write_if
        aw = write_if.aw_channel._transaction_obj()
        aw.awaddr = addr
        aw.awprot = prot
        w = write_if.w_channel._transaction_obj()
        w.wdata = data
        w.wstrb = strb
        await write_if.aw_channel.send(aw)
        await write_if.w_channel.send(w)
        b = await write_if.b_channel.recv()
        return int(b.bresp)

    async def read_raw(self, addr, prot=0):
        """One AXI-Lite read beat. Returns (RDATA, RRESP). Must not overlap
        with master.read()."""
        read_if = self.master.read_if
        ar = read_if.ar_channel._transaction_obj()
        ar.araddr = addr
        ar.arprot = prot
        await read_if.ar_channel.send(ar)
        r = await read_if.r_channel.recv()
        return int(r.rdata), int(r.rresp)
