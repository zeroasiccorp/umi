from umi.common import UMI
from umi.sumi.umi_endpoint.umi_endpoint import Endpoint
from lambdalib.ramlib import Syncfifo


class UartXactor(UMI):
    def __init__(self):
        super().__init__('uart_xactor',
                         files=['rtl/uart_xactor.v'],
                         deps=[Endpoint(), Syncfifo()])


if __name__ == "__main__":
    d = UartXactor()
    d.write_fileset(f"{d.name}.f", fileset="rtl")
