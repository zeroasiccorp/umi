import os
import random

import cocotb

from adapters.umi_address_remap.env import AddressRemapEnv, RemapConfig


def random_config(env):
    """Random configuration with IDs drawn from a small pool so that entries,
    the chipid and the window overlap often."""
    pool = [random.getrandbits(env.idw) for _ in range(6)] + [0]
    chipid = random.choice(pool)
    old = [random.choice(pool + [random.getrandbits(env.idw)]) for _ in range(env.nmaps)]
    new = [random.getrandbits(env.idw) for _ in range(env.nmaps)]

    window_id = random.choice(pool)
    low = env.make_addr(window_id, random.getrandbits(env.idsb), random.getrandbits(env.aw - env.idsb - env.idw))
    high = low + random.choice([0, 1, random.getrandbits(16), random.getrandbits(env.idsb + 2)])
    high = min(high, env.aw_mask)
    if random.random() < 0.1:
        # Empty window
        low, high = high + 1, low
    offset = random.getrandbits(env.aw)
    return RemapConfig(chipid, old, new, low, high, offset), pool


def random_dstaddr(env, cfg, pool):
    kind = random.random()
    if kind < 0.3:
        # Near or inside the window, including both bounds
        base = random.choice([cfg.low, cfg.high])
        return (base + random.randint(-2, 2)) & env.aw_mask
    if kind < 0.8:
        chip_id = random.choice(pool + cfg.old)
        return env.make_addr(chip_id, random.getrandbits(env.idsb), random.getrandbits(env.aw - env.idsb - env.idw))
    return random.getrandbits(env.aw)


@cocotb.test()
@cocotb.parametrize(
    n_configs=[int(50 * float(os.getenv("RAND_TEST_LEN_SCALER", default=1)))],
    n_vectors=[100],
)
async def test_random(dut, n_configs=50, n_vectors=100):
    """Random configurations and inputs checked against the reference model."""
    env = AddressRemapEnv(dut)

    stats = {"local": 0, "offset": 0, "remap": 0, "none": 0}
    for _ in range(n_configs):
        cfg, pool = random_config(env)
        env.apply_config(cfg)
        for _ in range(n_vectors):
            da = random_dstaddr(env, cfg, pool)
            await env.check(da)

            if env.get_id(da) == cfg.chipid:
                stats["local"] += 1
            elif cfg.low <= da <= cfg.high:
                stats["offset"] += 1
            elif env.get_id(da) in cfg.old:
                stats["remap"] += 1
            else:
                stats["none"] += 1

    dut._log.info(f"Vector classes: {stats}")
    for key, count in stats.items():
        assert count > 0, f"random stimulus never hit the '{key}' case"
