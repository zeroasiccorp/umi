import os
from random import randint, randbytes, choices

import cocotb
from cocotb.triggers import Event, Combine

from cocotb_bus.drivers import BitDriver

from cocotbext.umi.sumi import SumiCmdType
from cocotbext.umi.utils.generators import random_toggle_generator
from adapters.umi2axil.env import UMI2AXILEnv, make_request


@cocotb.test(timeout_time=50, timeout_unit="ms")
@cocotb.parametrize(
    valid_gen=[None, random_toggle_generator()],
    ready_gen=[None, random_toggle_generator()],
    axi_pause=[False, True],
    test_n_transactions=[int(256 * float(os.getenv("RAND_TEST_LEN_SCALER", default=1)))],
)
async def test_random_stimulus(
    dut,
    valid_gen=None,
    ready_gen=None,
    axi_pause=False,
    test_n_transactions=256
):
    """
    Random reads, writes and posted writes of random SIZE, LEN, bus width
    aligned address and CMD fields, with random valid/ready on the UMI side and random ready and
    valid pauses on every AXI-Lite channel. Responses, AXI beats and the
    final memory are checked against the reference model.
    """
    env = UMI2AXILEnv(dut, umi_valid_gen=valid_gen, axi_pause=axi_pause, mem_size=2**12)
    await env.start()

    if ready_gen is None:
        dut.udev_resp_ready.value = 1
    else:
        BitDriver(signal=dut.udev_resp_ready, clk=env.clk).start(generator=ready_gen)

    max_size = (env.bus_bytes - 1).bit_length()
    send_events = []
    for _ in range(test_n_transactions):
        opcode = choices(
            [SumiCmdType.UMI_REQ_READ, SumiCmdType.UMI_REQ_WRITE, SumiCmdType.UMI_REQ_POSTED],
            weights=[0.4, 0.3, 0.3],
        )[0]
        size = randint(0, max_size)
        # Writes carry at most one bus width of data; reads up to four
        max_words = (env.bus_bytes >> size) * (4 if opcode == SumiCmdType.UMI_REQ_READ else 1)
        length = randint(0, max_words - 1)
        nbytes = (length + 1) << size
        # Bus width aligned start (lane offsets: see test_unaligned)
        addr = randint(0, (env.mem_size - nbytes) // env.bus_bytes) * env.bus_bytes
        srcaddr = randint(0, 2**48 - 1)

        req = make_request(
            opcode, addr, srcaddr, size, length, randbytes(nbytes),
            eom=randint(0, 1), eof=randint(0, 1), qos=randint(0, 15),
            prot=randint(0, 3), hostid=randint(0, 31), u=randint(0, 3),
        )
        env.expect(req)
        e = Event()
        env.sumi_driver.append(req, event=e)
        send_events.append(e)

    await Combine(*(e.wait() for e in send_events))
    await env.wait_done()

    env.check_memory()
    raise env.scoreboard.result
