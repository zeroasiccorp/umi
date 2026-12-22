from umi.common import UMI
from umi.sumi.umi_endpoint.umi_endpoint import Endpoint
from lambdalib.ramlib import Syncfifo


class UART(UMI):
    def __init__(self):
        super().__init__('umi_uart',
                         files=['rtl/umi_uart.v'],
                         deps=[Endpoint(), Syncfifo()])


if __name__ == "__main__":
    d = UART()
    d.write_fileset(f"{d.name}.f", fileset="rtl")
