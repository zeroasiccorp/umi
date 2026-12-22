import cocotb

from cocotb.handle import SimHandleBase
from cocotb.triggers import ClockCycles

from cocotbext.umi.sumi import SumiCmdType
from adapters.umi2axil.env import UMI2AXILEnv, make_request


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def test_backpressure(dut: SimHandleBase):
    """
    Response backpressure:
      1. udev_resp_ready low: the response is held, the AXI B/R handshake
         waits and no further request is accepted (one request in flight)
      2. Raise ready: the response and the queued requests complete
    """
    env = UMI2AXILEnv(dut)
    await env.start()

    size = (env.bus_bytes - 1).bit_length()
    data = (0xDEADBEEF).to_bytes(env.bus_bytes, "little")

    for opcode in (SumiCmdType.UMI_REQ_WRITE, SumiCmdType.UMI_REQ_READ):
        dut.udev_resp_ready.value = 0
        first = make_request(opcode, 0x100, 0x11_0000, size, 0, data)
        second = make_request(SumiCmdType.UMI_REQ_READ, 0x100, 0x22_0000, size, 0)
        env.expect(first)
        env.sumi_driver.append(first)
        await ClockCycles(env.clk, 100)
        env.expect(second)
        env.sumi_driver.append(second)
        await ClockCycles(env.clk, 100)

        assert int(dut.udev_resp_valid.value) == 1, "response should be valid"
        assert len(env.expected_responses) == 2, "response consumed while ready was low"
        assert int(dut.udev_req_ready.value) == 0, "second request accepted while the first is in flight"
        if opcode == SumiCmdType.UMI_REQ_WRITE:
            assert int(dut.axi_bready.value) == 0, "B accepted while udev_resp_ready is low"
        else:
            assert int(dut.axi_rready.value) == 0, "R accepted while udev_resp_ready is low"

        dut.udev_resp_ready.value = 1
        await env.wait_done()

    # A posted write also waits for udev_resp_ready before taking the B beat
    dut.udev_resp_ready.value = 0
    posted = make_request(SumiCmdType.UMI_REQ_POSTED, 0x200, 0x0, size, 0, data)
    env.expect(posted)
    env.sumi_driver.append(posted)
    await ClockCycles(env.clk, 100)
    assert int(dut.axi_bvalid.value) == 1 and int(dut.axi_bready.value) == 0
    dut.udev_resp_ready.value = 1
    await env.wait_done()

    env.check_memory()
    raise env.scoreboard.result
