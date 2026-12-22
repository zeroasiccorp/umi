import cocotb

from cocotb.handle import SimHandleBase

from cocotbext.axi import AxiProt, AxiResp
from adapters.axil2umi.env import AXIL2UMIEnv


@cocotb.test(timeout_time=1, timeout_unit="ms")
async def test_error_resp(dut: SimHandleBase):
    """
    UMI ERR maps to BRESP/RRESP with the same encoding (Appendix A.3.2:
    OK/OKAY, EXOK/EXOKAY, DEVERR/SLVERR, NETERR/DECERR).
    """
    env = AXIL2UMIEnv(dut)
    await env.start()

    bb = env.bus_bytes
    for err in range(4):
        env.device.err_fn = lambda req, err=err: err
        addr = 0x400 + bb * err
        data = bytes(range(err, err + bb))

        resp = await env.master.write(addr, data, prot=AxiProt(0))
        assert resp.resp == AxiResp(err), f"UMI ERR {err}: BRESP {resp.resp}"

        resp = await env.master.read(addr, bb, prot=AxiProt(0))
        assert resp.resp == AxiResp(err), f"UMI ERR {err}: RRESP {resp.resp}"
        assert resp.data == data
