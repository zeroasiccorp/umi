import cocotb

from cocotb.handle import SimHandleBase
from cocotb_bus.drivers import BitDriver

from cocotbext.umi.sumi import SumiCmdType
from cocotbext.umi.utils.generators import random_toggle_generator
from adapters.umi2axil.env import UMI2AXILEnv, make_request


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def test_basic_WR(dut: SimHandleBase):
    """
    Single-word writes and reads of every SIZE up to the bus width, at bus
    width aligned addresses (sub-bus lane offsets: see test_unaligned):
      1. Write, then check the AXI-Lite memory and the AXI beats
      2. Read back, the response carries the written data
      3. Response cmd mirrors the request and dstaddr is the request srcaddr
    """
    env = UMI2AXILEnv(dut)
    await env.start()

    BitDriver(signal=dut.udev_resp_ready, clk=env.clk).start(generator=random_toggle_generator())

    srcaddr = 0x0000_1234_5600_0000
    max_size = (env.bus_bytes - 1).bit_length()
    for size in range(max_size + 1):
        nbytes = 1 << size
        for lane in range(4):
            addr = 0x100 + 0x40 * size + env.bus_bytes * lane
            data = bytes((0x10 * size + lane + i) & 0xFF for i in range(nbytes))

            await env.send(make_request(SumiCmdType.UMI_REQ_WRITE, addr, srcaddr + addr, size, 0, data,
                                        prot=size & 3, qos=lane & 0xF, hostid=lane))
            await env.wait_done()

            mem = env.ram.read(addr, nbytes)
            assert mem == data, f"size {size} write at 0x{addr:x}: expected {data.hex()}, got {mem.hex()}"

            await env.send(make_request(SumiCmdType.UMI_REQ_READ, addr, srcaddr + addr, size, 0,
                                        prot=size & 3, qos=lane & 0xF, hostid=lane))
            await env.wait_done()

    env.check_memory()
    raise env.scoreboard.result
