import os
import random

import cocotb
from cocotb.triggers import ClockCycles, Combine

from cocotbext.axi import AxiProt, AxiResp
from cocotbext.umi.sumi import SumiCmdType
from cocotbext.umi.utils.generators import random_toggle_generator
from adapters.axil2umi.env import AXIL2UMIEnv


async def worker(env, base, region_bytes, n_ops):
    """Random writes and reads in [base, base + region_bytes), checked
    against a model of the region. Starts are bus aligned (unaligned:
    see test_strobes); lengths are random, so the last beat of a write
    has a partial contiguous WSTRB."""
    bb = env.bus_bytes
    model = bytearray(region_bytes)
    for _ in range(n_ops):
        length = random.randint(1, 3 * bb)
        offset = random.randint(0, (region_bytes - length) // bb) * bb
        addr = base + offset
        prot = random.randint(0, 7)
        if random.random() < 0.5:
            data = random.randbytes(length)
            resp = await env.master.write(addr, data, prot=AxiProt(prot))
            assert resp.resp == AxiResp.OKAY, f"write 0x{addr:x}: BRESP {resp.resp}"
            model[offset:offset + length] = data
        else:
            resp = await env.master.read(addr, length, prot=AxiProt(prot))
            assert resp.resp == AxiResp.OKAY, f"read 0x{addr:x}: RRESP {resp.resp}"
            expected = bytes(model[offset:offset + length])
            assert resp.data == expected, f"read 0x{addr:x}: {resp.data.hex()}, expected {expected.hex()}"
    assert env.device.read(base, region_bytes) == bytes(model), f"region 0x{base:x} differs from model"


@cocotb.test(timeout_time=50, timeout_unit="ms")
@cocotb.parametrize(
    resp_valid_gen=[None, random_toggle_generator()],
    req_ready_gen=[None, random_toggle_generator()],
    axi_pause=[False, True],
    test_n_transactions=[int(128 * float(os.getenv("RAND_TEST_LEN_SCALER", default=1)))],
)
async def test_random_stimulus(
    dut,
    resp_valid_gen=None,
    req_ready_gen=None,
    axi_pause=False,
    test_n_transactions=128
):
    """
    Two concurrent AXI-Lite streams of random reads and writes on disjoint
    regions, with random UMI request ready, UMI response valid and AXI
    channel pauses. Every UMI request is checked for SIZE=0, EOM=1, the
    LEN implied by its opcode and the srcaddr from chipid/local_routing.
    """
    env = AXIL2UMIEnv(
        dut,
        chipid=random.getrandbits(int(dut.IDW.value)),
        local_routing=random.getrandbits(16),
        resp_valid_gen=resp_valid_gen,
        req_ready_gen=req_ready_gen,
        axi_pause=axi_pause,
    )
    await env.start()

    region = 0x400
    workers = [
        cocotb.start_soon(worker(env, 0x0000_0000_0001_0000, region, test_n_transactions)),
        cocotb.start_soon(worker(env, 0x00FF_0000_0002_0000, region, test_n_transactions)),
    ]
    await Combine(*workers)
    await ClockCycles(env.clk, 10)

    bb = env.bus_bytes
    for req in env.device.requests:
        opcode = int(req.cmd.cmd_type)
        assert opcode in (SumiCmdType.UMI_REQ_WRITE, SumiCmdType.UMI_REQ_READ)
        assert int(req.cmd.size) == 0 and int(req.cmd.eom) == 1
        assert int(req.sa) == env.expected_srcaddr(), f"srcaddr 0x{int(req.sa):x}"
        if opcode == SumiCmdType.UMI_REQ_READ:
            assert int(req.cmd.len) == bb - 1
            assert int(req.da) % bb == 0
    dut._log.info(f"{len(env.device.requests)} UMI requests checked")
