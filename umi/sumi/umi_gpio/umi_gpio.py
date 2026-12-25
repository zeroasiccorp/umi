from umi.common import UMI
from umi.sumi.umi_pack.umi_pack import Pack
from umi.sumi.umi_unpack.umi_unpack import Unpack


class GPIO(UMI):
    def __init__(self):
        super().__init__('umi_gpio',
                         files=['rtl/umi_gpio.v'],
                         deps=[Pack(), Unpack()])


if __name__ == "__main__":
    d = GPIO()
    d.write_fileset(f"{d.name}.f", fileset="rtl")
