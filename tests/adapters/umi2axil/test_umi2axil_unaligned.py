import cocotb

from cocotb.handle import SimHandleBase

from cocotbext.umi.sumi import SumiCmdType
from adapters.umi2axil.env import UMI2AXILEnv, make_request


# RTL bug, umi/adapters/umi2axil/rtl/umi2axil.v lines 199 and 348: the shift
# amount (req_data_shift << 3) is self-determined, DWLOG bits wide, so the
# byte-to-bit conversion is truncated (to 0 for DW=64). WDATA is not moved to
# the lane of dstaddr although WSTRB is, and RDATA is not moved down to lane
# 0 of the response: every access whose dstaddr is not bus width aligned
# writes and returns the wrong bytes.
@cocotb.test(timeout_time=1, timeout_unit="ms", expect_fail=True)
async def test_unaligned(dut: SimHandleBase):
    """
    Requests whose dstaddr is not bus width aligned:
      1. Sub-word reads of preloaded memory at every lane offset
      2. Sub-word writes and reads at every lane offset
      3. Requests crossing the bus width boundary, split in two
    """
    env = UMI2AXILEnv(dut)
    await env.start()
    dut.udev_resp_ready.value = 1

    bb = env.bus_bytes
    max_size = (bb - 1).bit_length()
    srcaddr = 0x0000_0042_0000_0000

    pattern = bytes((0x40 + i) & 0xFF for i in range(0x400))
    env.ram.write(0, pattern)
    env.model[0:len(pattern)] = pattern
    for size in range(max_size):
        nbytes = 1 << size
        for lane in range(nbytes, bb, nbytes):
            addr = 0x200 + 0x40 * size + lane
            await env.send(make_request(SumiCmdType.UMI_REQ_READ, addr, srcaddr + addr, size, 0))
            await env.wait_done()

    for size in range(max_size):
        nbytes = 1 << size
        for lane in range(nbytes, bb, nbytes):
            addr = 0x100 + 0x40 * size + lane
            data = bytes((0x10 * size + lane + i + 1) & 0xFF for i in range(nbytes))
            await env.send(make_request(SumiCmdType.UMI_REQ_WRITE, addr, srcaddr + addr, size, 0, data))
            await env.send(make_request(SumiCmdType.UMI_REQ_READ, addr, srcaddr + addr, size, 0))
            await env.wait_done()

    # Crossing the boundary: SIZE=0 LEN=bb-1 at lane 5 is split 3 + 5
    data = bytes(range(0xA0, 0xA0 + bb))
    await env.send(make_request(SumiCmdType.UMI_REQ_WRITE, 0x305, srcaddr, 0, bb - 1, data))
    await env.send(make_request(SumiCmdType.UMI_REQ_READ, 0x305, srcaddr, 0, bb - 1))
    await env.send(make_request(SumiCmdType.UMI_REQ_READ, 0x303, srcaddr, 0, 2 * bb - 1))
    await env.wait_done()

    env.check_memory()
    raise env.scoreboard.result
