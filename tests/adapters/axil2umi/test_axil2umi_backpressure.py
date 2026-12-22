import cocotb

from cocotb.handle import SimHandleBase
from cocotb.triggers import ClockCycles

from cocotbext.axi import AxiProt, AxiResp
from cocotbext.umi.sumi import SumiCmdType
from adapters.axil2umi.env import AXIL2UMIEnv


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def test_backpressure(dut: SimHandleBase):
    """
      1. uhost_req_ready low: the UMI request is held, no further AXI
         address is accepted (one transaction in flight)
      2. BREADY low: the adapter takes the UMI write response (a write may
         be several UMI writes) and B stays valid until BREADY rises
      3. RREADY low: the UMI read response is held
    """
    env = AXIL2UMIEnv(dut)
    await env.start()

    bb = env.bus_bytes
    requests = env.device.requests
    data = bytes(range(0x10, 0x10 + bb))

    # 1. Request backpressure
    dut.uhost_req_ready.value = 0
    wr = cocotb.start_soon(env.master.write(0x100, data, prot=AxiProt(0)))
    await ClockCycles(env.clk, 100)
    assert int(dut.uhost_req_valid.value) == 1, "UMI write request not presented"
    held = (int(dut.uhost_req_cmd.value), int(dut.uhost_req_dstaddr.value), int(dut.uhost_req_data.value))
    assert not requests and not wr.done()
    assert int(dut.axi_awready.value) == 0 and int(dut.axi_arready.value) == 0, \
        "new AXI address accepted while a transaction is in flight"
    await ClockCycles(env.clk, 20)
    assert held == (int(dut.uhost_req_cmd.value), int(dut.uhost_req_dstaddr.value), int(dut.uhost_req_data.value)), \
        "UMI request changed while valid and not ready"
    dut.uhost_req_ready.value = 1
    await wr
    assert wr.result().resp == AxiResp.OKAY
    env.check_request(requests[-1], SumiCmdType.UMI_REQ_WRITE, 0x100, bb - 1, 0, data)

    # 2. Write response backpressure
    b_channel = env.master.write_if.b_channel
    b_channel.pause = True
    wr = cocotb.start_soon(env.master.write(0x200, data, prot=AxiProt(0)))
    await ClockCycles(env.clk, 100)
    assert int(dut.uhost_resp_valid.value) == 0, "UMI write response not taken"
    assert int(dut.axi_bvalid.value) == 1 and not wr.done()
    b_channel.pause = False
    await wr
    assert wr.result().resp == AxiResp.OKAY

    # 3. Read response backpressure
    r_channel = env.master.read_if.r_channel
    r_channel.pause = True
    rd = cocotb.start_soon(env.master.read(0x200, bb, prot=AxiProt(0)))
    await ClockCycles(env.clk, 100)
    assert int(dut.uhost_resp_valid.value) == 1 and int(dut.uhost_resp_ready.value) == 0
    assert int(dut.axi_rvalid.value) == 1 and not rd.done()
    r_channel.pause = False
    await rd
    assert rd.result().data == data
