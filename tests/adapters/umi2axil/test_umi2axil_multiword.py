import cocotb

from cocotb.handle import SimHandleBase

from cocotbext.umi.sumi import SumiCmdType
from adapters.umi2axil.env import UMI2AXILEnv, make_request, split_pieces


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def test_multiword(dut: SimHandleBase):
    """
    Requests with LEN > 0. The adapter splits every request at the bus width
    boundary (umi_fifoflex SPLIT=1) and issues one AXI-Lite access, and one
    UMI response, per piece (README 4.1.1: SIZE, OPCODE copied, DA of the
    responses incrementing, EOM only on the last).
    """
    env = UMI2AXILEnv(dut)
    await env.start()
    dut.udev_resp_ready.value = 1

    bb = env.bus_bytes
    pattern = bytes((0x30 + i) & 0xFF for i in range(0x400))
    env.ram.write(0, pattern)
    env.model[0:len(pattern)] = pattern

    cases = [
        # opcode, addr, size, len (addresses aligned to the bus width;
        # requests starting at a lane offset: see test_unaligned)
        (SumiCmdType.UMI_REQ_WRITE, 0x100, 0, bb - 1),        # bytes filling the bus, one beat
        (SumiCmdType.UMI_REQ_WRITE, 0x110, 1, bb // 2 - 2),   # halfwords, partial strobe
        (SumiCmdType.UMI_REQ_WRITE, 0x120, 2, bb // 4 - 1),   # words filling the bus
        (SumiCmdType.UMI_REQ_WRITE, 0x130, 0, 2),             # three bytes
        (SumiCmdType.UMI_REQ_READ, 0x100, 0, bb - 1),
        (SumiCmdType.UMI_REQ_READ, 0x130, 0, 2),
        (SumiCmdType.UMI_REQ_READ, 0x200, 3, 3),              # 4 words of 8 bytes: four beats
        (SumiCmdType.UMI_REQ_READ, 0x208, 0, 2 * bb + 2),     # three beats, last one partial
        (SumiCmdType.UMI_REQ_READ, 0x300, 0, 255),            # maximum LEN
    ]

    srcaddr = 0x0000_00AB_CD00_0000
    for i, (opcode, addr, size, length) in enumerate(cases):
        data = bytes((0x80 + 7 * i + j) & 0xFF for j in range((length + 1) << size))
        req = make_request(opcode, addr, srcaddr + 0x1000 * i, size, length, data)
        pieces = split_pieces(addr, size, length, bb)
        responses = env.expect(req)
        assert len(responses) == len(pieces)
        dut._log.info(f"case {i}: opcode {int(opcode)} addr 0x{addr:x} SIZE {size} LEN {length} "
                      f"-> {len(pieces)} AXI beats and responses")
        await env.sumi_driver.send(req)
        await env.wait_done()

    env.check_memory()
    raise env.scoreboard.result
