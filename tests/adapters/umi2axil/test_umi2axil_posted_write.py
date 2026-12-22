import cocotb

from cocotb.handle import SimHandleBase
from cocotb_bus.drivers import BitDriver

from cocotbext.umi.sumi import SumiCmdType
from cocotbext.umi.utils.generators import random_toggle_generator
from adapters.umi2axil.env import UMI2AXILEnv, make_request


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def test_posted_write(dut: SimHandleBase):
    """
    Posted writes produce AXI writes but no UMI response:
      1. Send posted writes of several SIZE and LEN
      2. Check the AXI memory; the scoreboard fails on any response
      3. Read back through UMI
    """
    env = UMI2AXILEnv(dut)
    await env.start()

    BitDriver(signal=dut.udev_resp_ready, clk=env.clk).start(generator=random_toggle_generator())

    writes = [
        (0x100, 3, 0, 0xDEADBEEFCAFEBABE),
        (0x208, 3, 0, 0x0123456789ABCDEF),
        (0x300, 2, 0, 0x12345678),
        (0x400, 0, 0, 0xA5),
        (0x500, 0, 7, 0x8877665544332211),
        (0x600, 1, 2, 0xCCBBAA998877),
    ]

    for addr, size, length, value in writes:
        data = value.to_bytes((length + 1) << size, "little")
        env.expect(make_request(SumiCmdType.UMI_REQ_POSTED, addr, 0x0, size, length, data))
        env.sumi_driver.append(make_request(SumiCmdType.UMI_REQ_POSTED, addr, 0x0, size, length, data))

    await env.wait_done()

    for addr, size, length, value in writes:
        nbytes = (length + 1) << size
        mem = env.ram.read(addr, nbytes)
        assert int.from_bytes(mem, "little") == value, (
            f"posted write at 0x{addr:x}: expected 0x{value:x}, got 0x{int.from_bytes(mem, 'little'):x}"
        )
    env.check_memory()

    for addr, size, length, value in writes:
        await env.send(make_request(SumiCmdType.UMI_REQ_READ, addr, 0xBEEF00, size, length))
    await env.wait_done()

    raise env.scoreboard.result
