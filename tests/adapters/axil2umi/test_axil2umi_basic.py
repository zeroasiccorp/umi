import random

import cocotb

from cocotb.handle import SimHandleBase
from cocotb.triggers import ClockCycles, Combine

from cocotbext.axi import AxiProt, AxiResp
from cocotbext.umi.sumi import SumiCmdType
from adapters.axil2umi.env import AXIL2UMIEnv


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def test_basic(dut: SimHandleBase):
    """
    Full-width AXI-Lite write then read-back, for every AWPROT/ARPROT value
    and several chipid/local_routing settings. Each UMI request is checked
    field by field: REQ_WR/REQ_RD, SIZE=0, LEN=bus bytes-1, EOM=1,
    PROT=AxPROT[1:0], dstaddr=AxADDR, srcaddr={chipid, local_routing, 24'b0}.
    """
    env = AXIL2UMIEnv(dut)
    await env.start()

    bb = env.bus_bytes
    requests = env.device.requests
    ids = [(0x0123, 0xBEEF), ((1 << env.idw) - 1, 0x0000), (0x0000, 0xFFFF)]
    for i, (chipid, local_routing) in enumerate(ids):
        env.set_ids(chipid, local_routing)
        for prot in range(8):
            addr = 0x0000_00AB_0000_1000 + 0x100 * i + bb * prot
            data = random.randbytes(bb)

            n = len(requests)
            resp = await env.master.write(addr, data, prot=AxiProt(prot))
            assert resp.resp == AxiResp.OKAY, f"BRESP {resp.resp}"
            assert len(requests) == n + 1, "expected exactly one UMI request per AXI write"
            env.check_request(requests[-1], SumiCmdType.UMI_REQ_WRITE, addr, bb - 1, prot & 3, data)
            assert env.device.read(addr, bb) == data

            resp = await env.master.read(addr, bb, prot=AxiProt(prot))
            assert resp.resp == AxiResp.OKAY, f"RRESP {resp.resp}"
            assert len(requests) == n + 2, "expected exactly one UMI request per AXI read"
            env.check_request(requests[-1], SumiCmdType.UMI_REQ_READ, addr, bb - 1, prot & 3)
            assert resp.data == data, f"read 0x{addr:x}: expected {data.hex()}, got {resp.data.hex()}"


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def test_concurrent_read_write(dut: SimHandleBase):
    """
    AW and AR presented in the same cycle: the adapter accepts both and
    serializes them on UMI (write first); both complete with correct data.
    """
    env = AXIL2UMIEnv(dut)
    await env.start()

    bb = env.bus_bytes
    for i in range(16):
        waddr = 0x1000 + bb * i
        raddr = 0x2000 + bb * i
        wdata = random.randbytes(bb)
        rdata = random.randbytes(bb)
        env.device.write(raddr, rdata)

        wr = cocotb.start_soon(env.master.write(waddr, wdata, prot=AxiProt(0)))
        rd = cocotb.start_soon(env.master.read(raddr, bb, prot=AxiProt(0)))
        await Combine(wr, rd)

        assert wr.result().resp == AxiResp.OKAY
        assert rd.result().resp == AxiResp.OKAY
        assert env.device.read(waddr, bb) == wdata
        assert rd.result().data == rdata, f"read {rd.result().data.hex()}, expected {rdata.hex()}"

    await ClockCycles(env.clk, 10)
