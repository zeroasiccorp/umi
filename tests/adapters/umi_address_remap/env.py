# Drives the combinational umi_address_remap and checks its outputs against
# a Python reference model of the behaviour described in
# umi/adapters/umi_address_remap/README.md.

import random

from cocotb.triggers import Timer


class RemapConfig:
    """One setting of the remap configuration inputs."""

    def __init__(self, chipid, old, new, low, high, offset):
        self.chipid = chipid
        self.old = list(old)
        self.new = list(new)
        self.low = low
        self.high = high
        self.offset = offset


class AddressRemapEnv:

    def __init__(self, dut):
        self.dut = dut
        self.aw = int(dut.AW.value)
        self.cw = int(dut.CW.value)
        self.dw = int(dut.DW.value)
        self.idw = int(dut.IDW.value)
        self.idsb = int(dut.IDSB.value)
        self.nmaps = int(dut.NMAPS.value)

        self.aw_mask = (1 << self.aw) - 1
        self.id_mask = (1 << self.idw) - 1

        self.cfg = None

    def get_id(self, addr):
        return (addr >> self.idsb) & self.id_mask

    def set_id(self, addr, chip_id):
        addr &= ~(self.id_mask << self.idsb)
        return addr | ((chip_id & self.id_mask) << self.idsb)

    def make_addr(self, chip_id, local, upper=0):
        """Build an address from an ID, an offset within the ID region and
        the bits above the ID field."""
        addr = local & ((1 << self.idsb) - 1)
        addr = self.set_id(addr, chip_id)
        addr |= upper << (self.idsb + self.idw)
        return addr & self.aw_mask

    def apply_config(self, cfg):
        self.cfg = cfg
        dut = self.dut
        old = 0
        new = 0
        for i in range(self.nmaps):
            old |= (cfg.old[i] & self.id_mask) << (self.idw * i)
            new |= (cfg.new[i] & self.id_mask) << (self.idw * i)
        dut.chipid.value = cfg.chipid
        dut.old_row_col_address.value = old
        dut.new_row_col_address.value = new
        dut.set_dstaddress_low.value = cfg.low
        dut.set_dstaddress_high.value = cfg.high
        dut.set_dstaddress_offset.value = cfg.offset

    def model_dstaddr(self, dstaddr):
        """Reference model of the output dstaddr (README behaviour)."""
        cfg = self.cfg
        chip_id = self.get_id(dstaddr)
        # Local transactions addressed with the own chipid are left as is
        if chip_id == cfg.chipid:
            return dstaddr
        # Offset window, inclusive bounds, takes priority over remap
        if cfg.low <= dstaddr <= cfg.high:
            return (dstaddr + cfg.offset) & self.aw_mask
        # Remap of the ID field; the first matching entry wins
        for i in range(self.nmaps):
            if chip_id == cfg.old[i]:
                return self.set_id(dstaddr, cfg.new[i])
        return dstaddr

    async def check(self, dstaddr, valid=None, ready=None, cmd=None, srcaddr=None, data=None):
        """Drive one input vector and compare every output with the model."""
        dut = self.dut
        if valid is None:
            valid = random.randint(0, 1)
        if ready is None:
            ready = random.randint(0, 1)
        if cmd is None:
            cmd = random.getrandbits(self.cw)
        if srcaddr is None:
            srcaddr = random.getrandbits(self.aw)
        if data is None:
            data = random.getrandbits(self.dw)

        dut.umi_in_valid.value = valid
        dut.umi_in_cmd.value = cmd
        dut.umi_in_dstaddr.value = dstaddr
        dut.umi_in_srcaddr.value = srcaddr
        dut.umi_in_data.value = data
        dut.umi_out_ready.value = ready

        await Timer(1, unit="ns")

        expected = self.model_dstaddr(dstaddr)
        got = int(dut.umi_out_dstaddr.value)
        assert got == expected, (
            f"dstaddr 0x{dstaddr:016x}: expected 0x{expected:016x}, got 0x{got:016x} "
            f"(chipid=0x{self.cfg.chipid:x} low=0x{self.cfg.low:x} high=0x{self.cfg.high:x} "
            f"offset=0x{self.cfg.offset:x} old={[hex(x) for x in self.cfg.old]} "
            f"new={[hex(x) for x in self.cfg.new]})"
        )
        assert int(dut.umi_out_valid.value) == valid, "umi_out_valid not passed through"
        assert int(dut.umi_in_ready.value) == ready, "umi_in_ready not passed through"
        assert int(dut.umi_out_cmd.value) == cmd, "umi_out_cmd not passed through"
        assert int(dut.umi_out_srcaddr.value) == srcaddr, "umi_out_srcaddr not passed through"
        assert int(dut.umi_out_data.value) == data, "umi_out_data not passed through"
        return got
