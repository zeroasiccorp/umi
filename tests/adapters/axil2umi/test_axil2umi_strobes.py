import random

import cocotb

from cocotb.handle import SimHandleBase

from cocotbext.axi import AxiProt, AxiResp
from cocotbext.umi.sumi import SumiCmdType
from adapters.axil2umi.env import AXIL2UMIEnv


def lanes_written(data_int, strb, bus_bytes, background):
    """AXI semantics: only the strobed lanes take the new data."""
    data = data_int.to_bytes(bus_bytes, "little")
    return bytes(data[i] if strb & (1 << i) else background[i] for i in range(bus_bytes))


async def write_and_check_memory(env, addr, strb):
    """Write one beat with wstrb=strb at a bus aligned address over a known
    background; return (expected word, word after the write)."""
    bb = env.bus_bytes
    background = bytes((0xE0 + i) & 0xFF for i in range(bb))
    env.device.write(addr, background)
    data_int = random.getrandbits(8 * bb)
    bresp = await env.write_raw(addr, data_int, strb)
    assert bresp == AxiResp.OKAY, f"wstrb 0x{strb:x}: BRESP {bresp}"
    return lanes_written(data_int, strb, bb, background), env.device.read(addr, bb), data_int


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def test_contiguous_strobes(dut: SimHandleBase):
    """
    Every contiguous WSTRB pattern at a bus aligned AWADDR. The adapter
    sends one REQ_WR with SIZE=0, LEN=popcount(wstrb)-1, dstaddr=AWADDR plus
    the first strobed lane, and the strobed bytes moved down to lane 0.
    """
    env = AXIL2UMIEnv(dut)
    await env.start()

    bb = env.bus_bytes
    requests = env.device.requests
    n_patterns = 0
    for first in range(bb):
        for count in range(1, bb - first + 1):
            strb = ((1 << count) - 1) << first
            addr = 0x0000_0012_3400_0000 + bb * n_patterns
            expected, got, data_int = await write_and_check_memory(env, addr, strb)
            payload = data_int.to_bytes(bb, "little")[first:first + count]
            env.check_request(requests[-1], SumiCmdType.UMI_REQ_WRITE, addr + first, count - 1, 0, payload)
            assert got == expected, f"wstrb 0x{strb:02x}: memory {got.hex()}, expected {expected.hex()}"
            n_patterns += 1
    assert n_patterns == bb * (bb + 1) // 2


# RTL limitation, umi/adapters/axil2umi/rtl/axil2umi.v lines 148-164 and
# 233-234: the adapter only takes popcount(wstrb) and the first strobed lane,
# and sends one contiguous REQ_WR of popcount bytes from that lane. A sparse
# WSTRB (holes between strobed lanes) writes the unstrobed bytes in the holes
# and drops the strobed bytes past them. AXI-Lite allows any WSTRB pattern.
@cocotb.test(timeout_time=1, timeout_unit="ms", expect_fail=True)
async def test_sparse_strobes(dut: SimHandleBase):
    """Sparse WSTRB patterns write exactly the strobed bytes."""
    env = AXIL2UMIEnv(dut)
    await env.start()

    for i, strb in enumerate([0b00000101, 0b10000001, 0b01100110, 0b10101010]):
        addr = 0x2000 + env.bus_bytes * i
        expected, got, _ = await write_and_check_memory(env, addr, strb)
        assert got == expected, f"wstrb 0x{strb:02x}: memory {got.hex()}, expected {expected.hex()}"


# RTL bug, umi/adapters/axil2umi/rtl/axil2umi.v line 234: with WSTRB=0 the
# LEN is popcount-1 = 0-1 = 255, so the adapter sends REQ_WR SIZE=0 LEN=255
# (256 bytes, more than the data bus carries) and the device writes the bus
# data at AWADDR. AXI allows WSTRB=0: the write must change no byte.
@cocotb.test(timeout_time=1, timeout_unit="ms", expect_fail=True)
async def test_zero_strobe(dut: SimHandleBase):
    """WSTRB=0 completes with OKAY and leaves memory unchanged."""
    env = AXIL2UMIEnv(dut)
    await env.start()

    expected, got, _ = await write_and_check_memory(env, 0x3000, 0)
    if env.device.requests:
        req = env.device.requests[-1]
        dut._log.info(f"WSTRB=0 sent UMI opcode 0x{int(req.cmd.cmd_type):x} SIZE {int(req.cmd.size)} "
                      f"LEN {int(req.cmd.len)} dstaddr 0x{int(req.da):x}")
    assert got == expected, f"wstrb 0: memory {got.hex()}, expected {expected.hex()}"


# RTL bug, umi/adapters/axil2umi/rtl/axil2umi.v line 263: dstaddr is
# AWADDR + first strobed lane. AXI byte lanes are fixed by the bus (lane i
# carries the byte at the word address + i), so an unaligned AWADDR counts
# the lane offset twice. cocotbext-axi AxiLiteMaster puts the unaligned
# start address on AWADDR of the first beat of a sub-word write.
@cocotb.test(timeout_time=1, timeout_unit="ms", expect_fail=True)
async def test_unaligned_write(dut: SimHandleBase):
    """Sub-word writes at unaligned AWADDR land at the AWADDR byte."""
    env = AXIL2UMIEnv(dut)
    await env.start()

    bb = env.bus_bytes
    for offset in range(1, bb):
        addr = 0x4000 + bb * offset
        env.device.write(addr, bytes(bb))
        data = bytes((0x50 + offset + i) & 0xFF for i in range(bb - offset))
        resp = await env.master.write(addr + offset, data, prot=AxiProt(0))
        assert resp.resp == AxiResp.OKAY
        got = env.device.read(addr, bb)
        assert got == bytes(offset) + data, (
            f"write of {len(data)} bytes at 0x{addr + offset:x}: memory {got.hex()}, "
            f"expected {(bytes(offset) + data).hex()}"
        )


# RTL bug, umi/adapters/axil2umi/rtl/axil2umi.v lines 235, 264 and 305: a read
# sends dstaddr=ARADDR, LEN=bus bytes-1 and returns the UMI data on RDATA
# lane 0. For an unaligned ARADDR the byte at ARADDR must be on lane
# ARADDR % bus bytes, so the data comes back shifted (and from the wrong
# addresses).
@cocotb.test(timeout_time=1, timeout_unit="ms", expect_fail=True)
async def test_unaligned_read(dut: SimHandleBase):
    """Sub-word reads at unaligned ARADDR return the bytes at ARADDR."""
    env = AXIL2UMIEnv(dut)
    await env.start()

    bb = env.bus_bytes
    pattern = bytes((0x20 + i) & 0xFF for i in range(4 * bb))
    env.device.write(0x5000, pattern)
    for offset in range(1, bb):
        addr = 0x5000 + bb + offset
        resp = await env.master.read(addr, bb - offset, prot=AxiProt(0))
        assert resp.resp == AxiResp.OKAY
        expected = env.device.read(addr, bb - offset)
        assert resp.data == expected, (
            f"read of {bb - offset} bytes at 0x{addr:x}: {resp.data.hex()}, expected {expected.hex()}"
        )
