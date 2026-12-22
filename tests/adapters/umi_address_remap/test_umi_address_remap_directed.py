import cocotb

from adapters.umi_address_remap.env import AddressRemapEnv, RemapConfig


CHIPID = 0x0102
OLD = [0x0000, 0x0010, 0x0011, 0x0012, 0x0013, 0x0014, 0x0015, 0x0016]
NEW = [0x0200, 0x0210, 0x0211, 0x0212, 0x0213, 0x0214, 0x0215, 0x0216]


def base_config(env, **kwargs):
    cfg = dict(
        chipid=CHIPID,
        old=OLD,
        new=NEW,
        # Empty window: low > high
        low=env.aw_mask,
        high=0,
        offset=0,
    )
    cfg.update(kwargs)
    return RemapConfig(**cfg)


@cocotb.test()
async def test_remap_entries(dut):
    """Each of the 8 entries remaps the ID field and keeps the other bits."""
    env = AddressRemapEnv(dut)
    env.apply_config(base_config(env))

    for i in range(env.nmaps):
        for upper in (0x00, 0xA5, 0xFF):
            da = env.make_addr(OLD[i], 0x12_3456_789A, upper)
            got = await env.check(da)
            assert got == env.make_addr(NEW[i], 0x12_3456_789A, upper), (
                f"entry {i}: 0x{da:016x} -> 0x{got:016x}"
            )

    # An ID with no entry passes through unchanged
    da = env.make_addr(0x0777, 0xABCD)
    assert await env.check(da) == da


@cocotb.test()
async def test_id0_remapped_local_chipid_not(dut):
    """ID 0 is remapped; the local chipid is never remapped or offset, even
    when an entry and the offset window both match it."""
    env = AddressRemapEnv(dut)
    old = list(OLD)
    old[3] = CHIPID
    local_lo = env.make_addr(CHIPID, 0)
    local_hi = env.make_addr(CHIPID, (1 << env.idsb) - 1)
    env.apply_config(base_config(env, old=old, low=local_lo, high=local_hi, offset=0x1000))

    # ID 0 (local alias) is remapped through entry 0
    da = env.make_addr(0, 0x8000_0000)
    assert await env.check(da) == env.make_addr(NEW[0], 0x8000_0000)

    # Own chipid: unchanged although entry 3 and the window match
    for local in (0, 0x8000_0000, (1 << env.idsb) - 1):
        da = env.make_addr(CHIPID, local)
        assert await env.check(da) == da, f"local address 0x{da:016x} was modified"


@cocotb.test()
async def test_chipid_zero(dut):
    """With chipid 0, ID 0 is the local chipid and is not remapped."""
    env = AddressRemapEnv(dut)
    env.apply_config(base_config(env, chipid=0))

    da = env.make_addr(0, 0x8000_0000)
    assert await env.check(da) == da
    da = env.make_addr(OLD[1], 0x40)
    assert await env.check(da) == env.make_addr(NEW[1], 0x40)


@cocotb.test()
async def test_offset_window_bounds(dut):
    """Window bounds are inclusive; just outside them the remap applies."""
    env = AddressRemapEnv(dut)
    low = env.make_addr(0, 0x8000_0000)
    high = env.make_addr(0, 0x8FFF_FFFF)
    offset = env.make_addr(OLD[1], 0) - low
    env.apply_config(base_config(env, low=low, high=high, offset=offset))

    for da in (low, low + 1, high - 1, high):
        assert await env.check(da) == (da + offset) & env.aw_mask, f"0x{da:016x} not offset"

    # Outside the window: ID 0 falls back to the remap entry
    for da in (low - 1, high + 1):
        assert await env.check(da) == env.set_id(da, NEW[0]), f"0x{da:016x} not remapped"


@cocotb.test()
async def test_offset_priority(dut):
    """Offset takes priority over remap: the offset address is not also remapped."""
    env = AddressRemapEnv(dut)
    # Window in the ID OLD[2] region, offset moves it into the OLD[4] region
    low = env.make_addr(OLD[2], 0x1000)
    high = env.make_addr(OLD[2], 0x1FFF)
    offset = env.make_addr(OLD[4], 0) - env.make_addr(OLD[2], 0)
    env.apply_config(base_config(env, low=low, high=high, offset=offset))

    da = env.make_addr(OLD[2], 0x1800)
    got = await env.check(da)
    assert got == env.make_addr(OLD[4], 0x1800), f"0x{da:016x} -> 0x{got:016x}"

    # Same ID outside the window is remapped
    da = env.make_addr(OLD[2], 0x2000)
    assert await env.check(da) == env.make_addr(NEW[2], 0x2000)


@cocotb.test()
async def test_offset_wraps(dut):
    """The offset add is modulo 2^AW."""
    env = AddressRemapEnv(dut)
    env.apply_config(base_config(env, low=0, high=env.aw_mask, offset=env.aw_mask))

    da = env.make_addr(0x0033, 0x100)
    assert await env.check(da) == da - 1


@cocotb.test()
async def test_duplicate_entries(dut):
    """Two entries with the same old ID: the lower index wins (RTL case
    order; the README does not specify this)."""
    env = AddressRemapEnv(dut)
    old = list(OLD)
    old[5] = OLD[1]
    env.apply_config(base_config(env, old=old))

    da = env.make_addr(OLD[1], 0x55)
    assert await env.check(da) == env.make_addr(NEW[1], 0x55)


@cocotb.test()
async def test_passthrough(dut):
    """valid, ready, cmd, srcaddr and data pass through for every combination."""
    env = AddressRemapEnv(dut)
    env.apply_config(base_config(env))

    for valid in (0, 1):
        for ready in (0, 1):
            for pattern in (0, (1 << env.dw) - 1):
                await env.check(
                    env.make_addr(OLD[0], 0x10),
                    valid=valid,
                    ready=ready,
                    cmd=pattern & ((1 << env.cw) - 1),
                    srcaddr=pattern & env.aw_mask,
                    data=pattern,
                )
