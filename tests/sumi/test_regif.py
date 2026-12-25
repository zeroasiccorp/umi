#!/usr/bin/env python3

# Copyright (C) 2023 Zero ASIC
# This code is licensed under Apache License 2.0 (see LICENSE for details)

import pytest
import numpy as np
from switchboard import UmiTxRx, PyUmiPacket, umi_pack


def test_regif(sumi_dut, random_seed, sb_umi_valid_mode, sb_umi_ready_mode):

    np.random.seed(random_seed)

    # launch the simulation
    sumi_dut.simulate(plusargs=[('valid_mode', sb_umi_valid_mode),
                                ('ready_mode', sb_umi_ready_mode)])

    # instantiate TX and RX queues.  note that these can be instantiated without
    # specifying a URI, in which case the URI can be specified later via the
    # "init" method

    host = UmiTxRx("host2dut_0.q", "dut2host_0.q", fresh=True)

    print("### Starting test ###")

    # regif accesses are all 32b wide and aligned
    for _ in range(10):
        addr = np.random.randint(0, 16) * 4
        # length should not cross the DW boundary - umi_mem_agent limitation
        data = np.random.randint(2**32, dtype=np.uint32)

        print(f"umi writing 0x{data:08x} to addr 0x{addr:08x}")
        host.write(addr, data)
        print(f"umi read from addr 0x{addr:08x}")
        val = host.read(addr, np.uint32)
        if not (val == data):
            print(f"ERROR umi read from addr 0x{addr:08x} expected {data} actual {val}")
            assert (val == data)


UMI_REQ_READ = 0x01
UMI_REQ_ATOMIC = 0x09
UMI_RESP_READ = 0x02
DEVERR = 2


def test_regif_unsupported(sumi_dut, random_seed, sb_umi_valid_mode,
                           sb_umi_ready_mode):

    np.random.seed(random_seed)

    sumi_dut.simulate(plusargs=[('valid_mode', sb_umi_valid_mode),
                                ('ready_mode', sb_umi_ready_mode)])

    host = UmiTxRx("host2dut_0.q", "dut2host_0.q", fresh=True)

    # one aligned 32-bit register is supported
    data = np.uint32(np.random.randint(2**32, dtype=np.uint32))
    host.write(0x10, data)
    assert host.read(0x10, np.uint32) == data

    # anything else cannot be executed and gets DEVERR with no data (README
    # 3.4.2, 3.3.9): a byte, a misaligned word, 64 bits, LEN > 0, an atomic
    for cmd, addr, nbytes in ((umi_pack(UMI_REQ_READ, 0, 0, 0), 0x10, 1),
                              (umi_pack(UMI_REQ_READ, 0, 2, 0), 0x11, 4),
                              (umi_pack(UMI_REQ_READ, 0, 3, 0), 0x10, 8),
                              (umi_pack(UMI_REQ_READ, 0, 2, 1), 0x10, 8),
                              (umi_pack(UMI_REQ_ATOMIC, 0, 2, 0), 0x10, 4)):
        host.send(PyUmiPacket(cmd=cmd, dstaddr=addr, srcaddr=0x1234,
                              data=np.zeros(nbytes, dtype=np.uint8)))
        resp = host.recv()
        assert (resp.cmd & 0x1f) == UMI_RESP_READ
        assert ((resp.cmd >> 25) & 0x3) == DEVERR
        assert resp.dstaddr == 0x1234
        assert not np.any(resp.data)

    # a read and an atomic leave the register unchanged (an atomic makes no
    # register cycle)
    assert host.read(0x10, np.uint32) == data


if __name__ == '__main__':
    pytest.main(['-s', '-q', __file__])
