import cocotb

from cocotb.clock import Clock
from cocotb.handle import SimHandleBase
from cocotb.triggers import ClockCycles, RisingEdge

from cocotbext.umi.sumi import SumiCmdType
from adapters.umi2axil.env import UMI2AXILEnv, make_request
from cocotb_utils import drive_reset


async def axi_responder(dut, bresps, rresps, rdata):
    """Minimal AXI-Lite subordinate answering with the given BRESP/RRESP
    values in order. Posted writes consume a BRESP too."""
    dut.axi_awready.value = 1
    dut.axi_wready.value = 1
    dut.axi_arready.value = 1
    dut.axi_bvalid.value = 0
    dut.axi_rvalid.value = 0
    dut.axi_bresp.value = 0
    dut.axi_rresp.value = 0
    dut.axi_rdata.value = 0
    aw_seen = 0
    w_seen = 0
    while True:
        await RisingEdge(dut.clk)
        if int(dut.axi_bvalid.value) and int(dut.axi_bready.value):
            dut.axi_bvalid.value = 0
        if int(dut.axi_rvalid.value) and int(dut.axi_rready.value):
            dut.axi_rvalid.value = 0
        if int(dut.axi_awvalid.value) and int(dut.axi_awready.value):
            aw_seen += 1
        if int(dut.axi_wvalid.value) and int(dut.axi_wready.value):
            w_seen += 1
        if aw_seen and w_seen:
            aw_seen -= 1
            w_seen -= 1
            dut.axi_bresp.value = bresps.pop(0)
            dut.axi_bvalid.value = 1
        if int(dut.axi_arvalid.value) and int(dut.axi_arready.value):
            dut.axi_rresp.value = rresps.pop(0)
            dut.axi_rdata.value = rdata
            dut.axi_rvalid.value = 1


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def test_error_resp(dut: SimHandleBase):
    """
    BRESP and RRESP map to the UMI ERR field with the same encoding
    (Appendix A.3.2: OKAY/OK, EXOKAY/EXOK, SLVERR/DEVERR, DECERR/NETERR).
    A posted write answered with an error produces no response.
    """
    env = UMI2AXILEnv(dut, axi_ram=False)
    dut.udev_resp_ready.value = 0
    await drive_reset(env.nreset, env.clk_period_ns)
    Clock(env.clk, env.clk_period_ns, unit="ns").start()

    rdata = 0x1122334455667788
    bresps = []
    rresps = []
    cocotb.start_soon(axi_responder(dut, bresps, rresps, rdata))
    await ClockCycles(env.clk, 10)
    dut.udev_resp_ready.value = 1

    size = (env.bus_bytes - 1).bit_length()
    for err in range(4):
        bresps.append(err)
        env.expect(make_request(SumiCmdType.UMI_REQ_WRITE, 0x100, 0x5500 + err, size, 0), err=err)
        await env.sumi_driver.send(make_request(SumiCmdType.UMI_REQ_WRITE, 0x100, 0x5500 + err, size, 0))

        # A posted write consumes a BRESP but is not answered
        bresps.append(err)
        env.expect(make_request(SumiCmdType.UMI_REQ_POSTED, 0x100, 0x5600 + err, size, 0), err=err)
        await env.sumi_driver.send(make_request(SumiCmdType.UMI_REQ_POSTED, 0x100, 0x5600 + err, size, 0))

        rresps.append(err)
        responses = env.expect(make_request(SumiCmdType.UMI_REQ_READ, 0x100, 0x5700 + err, size, 0), err=err)
        responses[0].data = rdata.to_bytes(env.bus_bytes, "little")
        await env.sumi_driver.send(make_request(SumiCmdType.UMI_REQ_READ, 0x100, 0x5700 + err, size, 0))

    for _ in range(1000):
        if not env.expected_responses:
            break
        await RisingEdge(env.clk)
    assert not env.expected_responses, "responses missing"
    assert not bresps and not rresps, "AXI responses not consumed"
    await ClockCycles(env.clk, 10)
    raise env.scoreboard.result
