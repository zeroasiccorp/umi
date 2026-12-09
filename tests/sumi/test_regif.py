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


def test_regif_lanes(sumi_dut, random_seed, sb_umi_valid_mode, sb_umi_ready_mode):

    np.random.seed(random_seed)

    sumi_dut.simulate(plusargs=[('valid_mode', sb_umi_valid_mode),
                                ('ready_mode', sb_umi_ready_mode)])

    host = UmiTxRx("host2dut_0.q", "dut2host_0.q", fresh=True)

    # byte and halfword writes land in their lanes, reads return them at bit 0
    host.write(0x10, np.uint32(0))
    host.write(0x11, np.uint8(0xa5))
    host.write(0x12, np.uint16(0xbeef))
    assert host.read(0x10, np.uint32) == 0xbeefa500
    assert host.read(0x13, np.uint8) == 0xbe
    assert host.read(0x12, np.uint16) == 0xbeef

    # 64-bit access: two 32-bit registers, low word at the lower address
    data = np.uint64(np.random.randint(2**63, dtype=np.uint64))
    host.write(0x20, data)
    assert host.read(0x20, np.uint32) == np.uint32(int(data) & 0xffffffff)
    assert host.read(0x24, np.uint32) == np.uint32(int(data) >> 32)
    assert host.read(0x20, np.uint64) == data

    # multi-word transfers (LEN > 0), crossing register boundaries
    block = np.random.randint(256, size=24, dtype=np.uint8)
    host.write(0x40, block)
    assert np.array_equal(host.read(0x40, 24, np.uint8), block)
    assert np.array_equal(host.read(0x42, 6, np.uint8), block[2:8])

    # requests it cannot execute get DEVERR and do not touch the registers
    before = host.read(0x40, np.uint32)
    for cmd, addr in ((umi_pack(UMI_REQ_ATOMIC, 0, 2, 0), 0x40),
                      (umi_pack(UMI_REQ_READ, 0, 2, 0), 0x41)):
        host.send(PyUmiPacket(cmd=cmd, dstaddr=addr, srcaddr=0x1234,
                              data=np.zeros(4, dtype=np.uint8)))
        resp = host.recv()
        assert (resp.cmd & 0x1f) == UMI_RESP_READ
        assert ((resp.cmd >> 25) & 0x3) == DEVERR
        assert resp.dstaddr == 0x1234
    assert host.read(0x40, np.uint32) == before


if __name__ == '__main__':
    pytest.main(['-s', '-q', __file__])
